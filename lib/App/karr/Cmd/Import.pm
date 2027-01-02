# ABSTRACT: Import a tasks/ file view back into the ref-backed board

package App::karr::Cmd::Import;
our $VERSION = '0.701';
use Moo;
use MooX::Cmd;
use MooX::Options (
  usage_string => 'USAGE: karr import DIR --yes [--dir PATH] [--json]',
);
use App::karr::Role::BoardAccess;
use App::karr::Role::Output;
use App::karr::Error qw( clean_error command_hint );
use Path::Tiny qw( path );

with 'App::karr::Role::BoardAccess', 'App::karr::Role::Output';

=head1 SYNOPSIS

    karr import ../board --yes
    karr import ../board --yes --json
    karr import ../board --yes --dir path/to/repo

=head1 DESCRIPTION

Reads the file view in C<DIR> -- a F<config.yml> plus a F<tasks/> directory of
Markdown cards, as written by C<karr materialize> or by kanban-md tooling --
back into the canonical C<refs/karr/*> board. C<DIR> is required and relative
to the current directory; C<--dir> names the board's repository and does not
change what C<DIR> means. Original task timestamps are preserved verbatim, and
a card the board already holds as the view has it is left as it is: importing
an unchanged view changes no ref and has nothing to push.

This is the destructive inverse of C<karr materialize>: a card that differs
from the file view is replaced by it, and task refs with no matching file are
deleted. It therefore requires an explicit C<--yes> acknowledgement, and,
because it mutates refs, it pulls before and pushes after like the other
writing commands.

The config is the one thing it does not replace. A F<config.yml> that has been
through another tool is not the whole board config any more -- kanban-md
rewrites the file as soon as it loads it and keeps only what its own schema
knows -- so the view is read as a set of changes rather than as the truth.
Keys it carries and karr models are adopted; keys it cannot express, C<foundation>
and C<lock_timeout> among them, keep what C<refs/karr/config> already said.
Without that, C<karr disable> was undone by a tool that never heard of it
(ticket #87). See L<App::karr::Config/reconcile_view_config>.

The task id counter moves forward across the bridge and never backwards: it
ends up at whichever is higher, one past the highest imported card or the
view's own C<next_id> (ticket #90).

Two things it will not do. A missing or empty F<tasks/> is refused rather than
read as "delete every task" -- deleting the whole board is what C<karr delete> is for.
Every card is parsed and its ID checked before any ref is written. A malformed
file, an ID that is not a canonical positive decimal integer, or duplicate IDs
aborts the import, naming the offending files without changing refs, and so
does a F<config.yml> that is no board config. This preflight guarantee does
not make later ref writes a transaction: see L</AN IMPORT THAT STOPS HALF WAY>.

=head1 DELETED AND REPLACED CARDS

The pull in front of the import brings in what other clones published since
the view was written, and the view then stands against that: a card another
clone created is not in it and is deleted, and a card another clone changed is
written over. After the count, the import therefore names what it took off the
board, on STDERR, one line each and only where there is something to name:

    Imported 1 task(s) from ../board into refs/karr/*
    Deleted: task 2, task 5
    Replaced with different content: task 1

C<Deleted> lists the cards whose refs were removed because the view does not
hold them. C<Replaced with different content> lists the cards written over a
card that read differently. Both are the answer of the write itself
(L<App::karr::BoardStore/serialize_from>). A card that is the same on the
board and in the view is not listed and not written, whatever bytes its ref
holds -- a view written by C<karr materialize> and imported unchanged names no
card and changes none -- and a card the view adds is written and not listed.
A card on the board that carries no C<created> or no C<updated> is read with
the current time for it, and C<karr materialize> writes that time into the
view: that is no difference, and the card on the board stays without the
stamp. A ref that held no readable card counts as replaced.

Under C<--json> the payload on STDOUT stays the array of imported cards, and
the two lines go to STDERR as they are: an array has no key for them.

They are said when the push has decided, like the count. Where the push fails
and the import stays in this clone, the count says so, the two lines follow as
they are, and the push failure comes last:

    Imported 1 task(s) from ../board into refs/karr/* (saved in this clone, may or may not be on the remote)
    Deleted: task 2, task 5
    Replaced with different content: task 1
    Push failed after 3 attempts: ...

The note is C<(saved in this clone, not on the remote)> where the remote
answered and did not take the push
(L<App::karr::Role::BoardAccess/sync_after_and_report>). C<karr sync>
publishes it later. Where the push took the import back, nothing
was deleted or replaced, and the push failure is all that is said.

=head1 AN IMPORT THAT STOPS HALF WAY

The view is checked as a whole before the first ref is written, so a card that
cannot be read, a bad or duplicate ID and a F<config.yml> that is no board
config stop the import with nothing changed. A ref that cannot be written or
removed is only found out when its turn comes -- a lock another process left
behind, a board too many writers are on at once, a full disk -- and the cards
in front of it are deleted or replaced by then. The import then names those,
with the same two lines and without a count, and logs them, before it ends
with the error:

    Deleted: task 4
    Replaced with different content: task 1
    karr: gave up updating ref refs/karr/tasks/5/data ...

What it changed until then stays changed and is pushed like any change of a
command that failed; the log entries go out with it.

=head1 ACTIVITY LOG

Each deleted card is logged as a C<delete> and each replaced card as an
C<edit>, both with the detail C<import>, under the Git user name of the clone
that imported:

    2027-01-02T10:00:00Z  agent-a         delete     task#2 import
    2027-01-02T10:00:00Z  agent-a         edit       task#1 import

The entries are written before the push and go out with it, so C<karr log> in
every other clone shows them after its next sync -- also those of an import
that stopped half way (L</AN IMPORT THAT STOPS HALF WAY>). Cards the import left as
they were, and cards it added, are not logged. The actions are the two the
log already knows for what happened to the card (L<App::karr::ActivityLog/ACTIONS>);
C<karr log --action delete> and C<--action edit> find them.

=head1 OPTIONS

=over 4

=item * C<--yes>

Required acknowledgement for the destructive replacement of refs from files.

=item * C<--json>

Print the imported tasks as a JSON array instead of a human-readable summary.
The cards the import deleted or replaced are still named on STDERR
(L</DELETED AND REPLACED CARDS>).

=back

=head1 SEE ALSO

L<karr>, L<App::karr>, L<App::karr::Cmd::Materialize>,
L<App::karr::Cmd::Restore>, L<App::karr::BoardStore>

=cut

option yes => (
  is => 'ro',
  doc => 'Acknowledge destructive replacement of refs from the file view',
);

sub execute {
  my ($self, $args_ref, $chain_ref) = @_;

  $self->check_positional_args($args_ref, 1);

  my ($dir) = $self->positional_args($args_ref);
  die "Usage: karr import DIR --yes [--json]\n"
    . command_hint( 'import', '../board', '--yes' ) . "\n"
    unless defined $dir && length $dir;

  # A directory named -x would be read as an option in a suggested command.
  my $arg = $dir =~ /\A-/ ? "./$dir" : $dir;

  # "Re-run with --yes" left the caller to reassemble the command line; the line
  # itself costs nothing and survives a `tail -n` (ticket k263).
  die "Importing the file view replaces refs/karr/tasks/* and config from $dir:\n"
    . command_hint( 'import', $arg, '--yes' ) . "\n"
    unless $self->yes;

  # Guard against wiping every task ref when there is no view to import: a
  # missing tasks/ directory would make serialize_from delete all task refs.
  my $store     = $self->store;
  my $board_dir = path($dir);    # relative to the current directory
  my $tasks_dir = $board_dir->child('tasks');
  die "No materialized task view found at $board_dir (no tasks/ directory).\n"
    . "Place a tasks/ directory there before importing, or write the view first:\n"
    . command_hint( 'materialize', $arg ) . "\n"
    unless $tasks_dir->is_dir;

  # Ticket #50: the directory existing is not the same as there being a view.
  # serialize_from prunes every ref the view does not mention, so an empty
  # tasks/ imported zero tasks, deleted the whole board and reported success.
  # Empty input means "nothing to import", never "delete everything".
  my @cards = $tasks_dir->children(qr/\.md$/);
  # Two suggestions, because there are two intents behind an empty view and no
  # way to tell them apart from here: refresh what the refs actually hold, or
  # take cards off the board on purpose. Both go last, in the order a caller
  # who did not mean to delete anything would want them.
  die "No task cards found in $tasks_dir -- the file view is empty.\n"
    . "Importing it would delete every task on the board. Refresh the view, or\n"
    . "remove tasks deliberately:\n"
    . command_hint( 'materialize', $arg ) . "\n"
    . command_hint( 'delete', 'ID' ) . "\n"
    unless @cards;

  # Writing command: pull before, push after, with SyncGuard insurance.
  $self->sync_before;

  # Filled by serialize_from as it goes, so that an import that stops half way
  # still knows what it took until then (k499): those refs are changed in this
  # clone and go out with the next push, the insurance push of this very
  # command included, and nothing but this command can say which cards they
  # were.
  my %took = ( deleted => [], replaced => [] );
  my @failed;
  eval { $store->serialize_from( $board_dir->stringify, \%took ); 1 }
    or push @failed, $@;

  # Before the push, so that the entries go out with the cards they are about,
  # and are taken back with them when the push takes the import back. Also for
  # an import that stopped: what it took until then is taken.
  eval { $self->_log_taken( \%took ); 1 }
    or push @failed, $@;

  if (@failed) {
    print STDERR $self->_taken_lines( \%took );
    # The command ends with the failure that came first; where the log could
    # not be written either, that is said in its own words, in front.
    my $died = shift @failed;
    print STDERR clean_error($_), "\n" for @failed;
    die $died;
  }

  # An import that left every ref as it was has nothing of its own a failed
  # push could leave behind in this clone.
  my $wrote = scalar( () = $self->git->journal_refs );

  # Said when the push has decided, like the count: an import that was taken
  # back has deleted and replaced nothing and is not reported at all, one whose
  # push merely failed is reported with what that means for it (k499).
  $self->sync_after_and_report( sub {
    my ($note) = @_;
    $note = '' unless $wrote;

    my @tasks = $store->load_tasks;
    my @taken = $self->_taken_lines( \%took );

    # The imported set is a task collection (like `list`), so --json always
    # emits an array -- never a bare object for a one-task board. An array has
    # no key for what the import took off the board, so that goes to STDERR
    # here too.
    if ( $self->json ) {
      $self->print_json([ map { $_->to_json_hash } @tasks ]);
      print STDERR @taken;
      return;
    }

    printf STDERR "Imported %d task(s) from %s into refs/karr/*%s\n",
      scalar @tasks, $board_dir, $note;
    print STDERR @taken;
  } );
}

# The pull in front of an import makes the view stand against what other clones
# published since it was written, so what the import took off the board is
# theirs as likely as this clone's (k419). Each such card gets the entry its
# own command would have written -- `delete` for a card the view does not hold,
# `edit` for one written over with different content -- with `import` as the
# detail. The action is not the command's name here: the vocabulary of the log
# is closed (App::karr::ActivityLog/ACTIONS), and a clone that meets an action
# outside it cannot join that log with its own on a pull.
sub _log_taken {
  my ( $self, $took ) = @_;
  my @entries = (
    ( map { [ delete => $_ ] } @{ $took->{deleted} } ),
    ( map { [ edit   => $_ ] } @{ $took->{replaced} } ),
  );
  for my $entry (@entries) {
    $self->append_log( $self->git,
      agent   => $self->log_agent,
      action  => $entry->[0],
      task_id => $entry->[1],
      detail  => 'import',
    );
  }
  return;
}

# One line for the deleted cards and one for the replaced ones, none for a
# list that is empty.
sub _taken_lines {
  my ( $self, $took ) = @_;
  my @lines = (
    [ 'Deleted',                         $took->{deleted} ],
    [ 'Replaced with different content', $took->{replaced} ],
  );
  return map { $_->[0] . ': ' . join( ', ', map { 'task ' . $_ } @{ $_->[1] } ) . "\n" }
    grep { @{ $_->[1] } } @lines;
}

1;
