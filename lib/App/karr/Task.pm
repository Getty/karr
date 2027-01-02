# ABSTRACT: Task object representing a single kanban card

package App::karr::Task;
our $VERSION = '0.701';
use Moo;
use Path::Tiny;
use Time::Piece;
use Carp qw( croak );
use App::karr::Config;
use App::karr::Encoding qw( yaml_dump yaml_load repair_mojibake );
# Imported empty on purpose: App::karr::Encoding owns every JSON crossing, so
# the encode_json/decode_json this module would otherwise pull in must not be
# reachable here. Only the boolean singletons are wanted -- see L</to_json_hash>.
use JSON::MaybeXS ();

=head1 SYNOPSIS

    my $task = App::karr::Task->new(
      id    => 1,
      title => 'Fix login bug',
    );

    $task->save('/tmp/karr-materialized/tasks');
    my $same = App::karr::Task->from_file('/tmp/karr-materialized/tasks/001-fix-login-bug.md');

=head1 DESCRIPTION

L<App::karr::Task> models a single task card and knows how to translate between
the in-memory object and the Markdown plus YAML frontmatter format used on
disk and in Git refs. The same Markdown document is stored in
C<refs/karr/tasks/*/data> and in temporary task files that commands materialize
while they run.

=head1 SEE ALSO

L<karr>, L<App::karr>, L<App::karr::BoardStore>, L<App::karr::Git>,
L<App::karr::Config>

=cut

has id           => ( is => 'ro', required => 1 );
has title        => ( is => 'rw', required => 1 );
has status       => ( is => 'rw', default => sub { 'backlog' } );
has priority     => ( is => 'rw', default => sub { 'medium' } );
has assignee     => ( is => 'rw', predicate => 1, clearer => 1 );
has tags         => ( is => 'rw', default => sub { [] } );
has due          => ( is => 'rw', predicate => 1, clearer => 1 );
has estimate     => ( is => 'rw', predicate => 1, clearer => 1 );
has class        => ( is => 'rw', default => sub { 'standard' } );
has parent       => ( is => 'rw', predicate => 1, clearer => 1 );
has depends_on   => ( is => 'rw', default => sub { [] } );
has body         => ( is => 'rw', default => sub { '' } );
has created      => ( is => 'ro', default => sub { gmtime->datetime . 'Z' } );
has updated      => ( is => 'rw', default => sub { gmtime->datetime . 'Z' } );
has claimed_by   => ( is => 'rw', predicate => 1, clearer => 1 );
has claimed_at   => ( is => 'rw', predicate => 1, clearer => 1 );
has blocked      => ( is => 'rw', predicate => 1, clearer => 1 );
has block_reason => ( is => 'rw', predicate => 1, clearer => 1 );
has started      => ( is => 'rw', predicate => 1, clearer => 1 );
has completed    => ( is => 'rw', predicate => 1, clearer => 1 );
has extra        => ( is => 'rw', default => sub { {} } );
has file_path    => ( is => 'rw', predicate => 1 );
has frontmatter_id => ( is => 'ro', predicate => 1 );

=attr id

The task's numeric identifier, immutable once set (C<< is => 'ro' >>). For a
task created through C<karr create> this comes from
L<App::karr::BoardStore/allocate_next_id>, which hands out the next free
integer atomically; L</from_file> and L</from_string> instead take whatever
C<id> the parsed frontmatter carries -- unless L</from_string> is told the ref
the document was read from, whose id then wins (see L</frontmatter_id>). Feeds
both L</filename> (zero-padded to three digits) and the ref path
C<refs/karr/tasks/ID/data> that L<App::karr::Git> writes to.

=attr title

The task's display title, required at construction. Lowercased and slugified
by L</slug> to build L</filename>, so renaming the title changes the
filename that L</save> would use when given a C<$dir>; L</save> called with
no C<$dir> keeps rewriting whatever L</file_path> already points at, even
after a rename.

=attr status

The task's current lifecycle column, defaulting to C<backlog> when not
given. This default is a fixed fallback for direct construction rather than
a board-aware one: C<karr create> resolves its own default from the
materialized board config (C<< $self->status // $defaults->{status} //
'backlog' >>) before this attribute's default is ever reached.
L<App::karr::Task> itself does not validate C<status> against the board's
configured statuses -- that is L<App::karr::Config/validate_status>'s job,
called by the commands that accept a C<--status> option.

=attr priority

The task's priority level, defaulting to C<medium>. Same relationship to
board config as L</status>: this default is the fallback for direct
construction, C<karr create> resolves its own default from
C<< $defaults->{priority} >> first, and validation against the board's
configured priority names happens in L<App::karr::Config/validate_priority>,
not here. C<karr pick> ranks candidates by it via the board's own
C<priorities> list (L<App::karr::Config/priorities>), with the most urgent
priority being the last entry in the list.

=attr assignee

Optional free-text "who this task belongs to", set via C<karr create
--assignee> or C<karr edit --assignee> and filtered on by C<karr list
--assignee>. Distinct from L</claimed_by>: this is a human-maintained note
with no expiry, while L</claimed_by> is the machine-enforced pick/claim lock
that C<karr pick> times out on its own.

=attr tags

Arrayref of free-text tag strings, defaulting to C<[]>. C<BUILD> guarantees
it is always an arrayref after construction -- a scalar frontmatter value
here (C<tags: urgent> instead of a YAML list) is rejected as a usage error at
parse time rather than dying later at a dereference in L</to_frontmatter>
(ticket #125). Every CLI surface that accepts tags (C<create>, C<edit>,
C<pick --tags>, C<list --tag>) does its own comma-splitting; this attribute
only ever holds the already-split list.

=attr due

Optional due date, stored as the bare C<YYYY-MM-DD> string kanban-md's
C<date.Date> expects. L<App::karr::Task> does not validate the format itself
-- L<App::karr::Config/validate_due> does, called by C<karr create>/C<edit>
before the value ever reaches here. Read by C<karr context>'s C<overdue>
section, compared against today's date as a string.

=attr estimate

Optional free-text time estimate, set via C<karr create --estimate>. Kept
verbatim with no parsing or validation anywhere in karr; C<karr show> prints
it as given.

=attr class

The task's class of service, defaulting to C<standard>. Same relationship to
board config as L</status> and L</priority>: this default is a fixed
fallback, C<karr create> resolves its own default from
C<< $defaults->{class} >> first, and L<App::karr::Config/validate_class>
does the validation. C<karr pick> ranks candidates by it, ahead of priority,
via the board's own C<classes> list (L<App::karr::Config/classes>), with
the most urgent class being the first entry.

=attr parent

Optional parent-task id, round-tripped through the frontmatter like any
other modelled field. Nothing in karr sets it: no command offers a
C<--parent> option, and no filtering, rendering or sorting consults it. One
command reads it -- C<karr delete> names a card carrying the id it is about to
remove as its parent, beside the cards that name it in C<depends_on>
(L<App::karr::Cmd::Delete/DEPENDENTS>, ticket #236) -- because C<karr import>
brings real values in from a kanban-md board, which does set the field. A
document carrying a C<parent> key otherwise survives a karr write unchanged
and stays inert as far as karr's own commands are concerned.

=attr depends_on

Arrayref of task ids this task depends on, defaulting to C<[]>, normalized
the same way as L</tags> (a lone scalar value is a parse-time usage error,
ticket #125). C<karr create --depends-on> validates every id against the
board before the new task's own id is allocated, so a rejected create burns
no id (ticket #124, under the same ordering rule as #54); C<karr
move>/C<edit --status>/C<pick> warn -- but do not block -- when a task is
taken up while a dependency listed here has not yet reached one of the
board's terminal statuses (L<App::karr::Role::DependencyCheck>, ticket #123).

=attr body

The Markdown body below the frontmatter delimiters, defaulting to C<''>.
Included in L</to_markdown> and L</to_json_hash> only when it has non-zero
length -- tested by length, not truth, so a body of literal C<"0"> is still
a body (ticket #78). Its lines end in LF: a CRLF in the document it was read
from is read as LF (L</from_string>), and LF is what L</to_markdown> writes.

=attr created

Full C<YYYY-MM-DDTHH:MM:SSZ> timestamp set once at construction and never
changed again (C<< is => 'ro' >>). Contrast with L</updated>, which starts
at the same value but moves on every later write.

=attr updated

Full timestamp, defaulting to the same "now" as L</created> at construction.
L<App::karr::Task> itself never bumps this; L<App::karr::BoardStore/save_task>
and L<App::karr::BoardStore/save_task_cas> do, stamping "now" on every write
to a ref that already exists, so a brand-new task keeps C<updated> equal to
C<created> until its first real edit. The restore/import path bypasses the
bump entirely (writing via L<App::karr::Git/save_task_ref> directly) to
preserve a document's original timestamps.

=attr claimed_by

Optional agent name holding a C<karr pick> claim, distinct from
L</assignee>. An empty string is treated as "unclaimed" -- kanban-md's own
idiom for C<omitempty> on this field -- and is normalized away to "unset" by
C<BUILD> rather than left as a predicate-true, empty-string claim (ticket
#98). Set together with L</claimed_at> by C<karr pick> and C<karr edit
--claim>; cleared together by the same commands' unclaim paths.

=attr claimed_at

Timestamp paired with L</claimed_by>, stamped when a claim is taken. C<karr
pick> compares it against the board's configured C<claim_timeout> to decide
whether an existing claim has expired and the task can be picked again.

=attr blocked

Boolean-only blocked flag; the invariant every reader relies on is that
C<has_blocked> is true if and only if the task is blocked (never "blocked
but false"). Only ever set through L</block>/L</unblock> or by parsing a
document -- writing C<< $task->blocked($reason) >> directly is exactly the
bug ticket #58 fixed. A legacy document with a free-text C<blocked> value
(karr up to 0.402) is migrated to the boolean-plus-L</block_reason> shape on
read.

=attr block_reason

Optional free-text reason paired with L</blocked>, set via L</block> or a
parsed document. Deliberately not symmetrical with L</unblock>: a document
that says C<blocked: false> while still carrying a C<block_reason> keeps
that reason, because dropping it would be the same silent frontmatter
deletion ticket #69 fixed -- only an explicit L</unblock> throws the reason
away.

=attr started

Full timestamp stamped by L</update_timestamps> on the first move out of the
board's first configured status, or backfilled to "now" when a task is
dragged straight to a terminal status without ever passing through
in-progress. Never reset by a later move, including a reopen -- the work did
begin then (ticket #68).

Before #68 this was stamped as a bare date, which reads as midnight and so
precedes the C<created> of any card filed and begun on the same day. Such a
stamp is not fixed on read; L<App::karr::Cmd::Repair> migrates it, and
anything measuring a duration from it has to reckon with the ordering until
that has been run.

=attr completed

Full timestamp stamped by L</update_timestamps> when a task reaches one of
the board's terminal statuses. Cleared when the task is reopened (moved back
out of a terminal status), but B<not> re-stamped by a later terminal-to-
terminal move -- C<done> -> C<archived> keeps the original completion
time, a deliberate difference from kanban-md, which re-stamps on every such
move (ticket #68).

=attr extra

Frontmatter keys karr does not model, kept verbatim so they survive a write.
kanban-md unmarshals into a struct and drops anything unknown; karr does not,
because the field it would delete is just as likely to be a hand-written note
or a newer kanban-md field as it is to be junk (ticket #69).

Keys are B<not> order-preserved: karr's YAML output is key-sorted, so a
passthrough field lands in alphabetical position rather than where the author
put it.

    my $kept = $task->extra->{custom_field};

=attr file_path

Set by L</from_file> and by L</save>, and has a predicate
(C<has_file_path>) but no clearer -- nothing in karr ever needs to forget
where a task was last written. Its absence is meaningful: a task that lives
only in C<refs/karr/*> and was never materialized to a file has no
C<file_path>, and L</save> called with no C<$dir> dies rather than guessing
one, directing the caller to L<App::karr::BoardStore/save_task> instead
(ticket #77).

=attr frontmatter_id

Set only on a card whose frontmatter names another id than the ref it was read
from (L</from_string> with C<ref_id>), and then holds what the frontmatter
said -- C<undef> when it named none, with C<id: ~> or with no C<id> key at all
(k465); C<has_frontmatter_id> is the question "does this card's payload disagree
with its ref". L</id> is the ref's id on such a card, so every command
addresses the ref it was asked for (k464). L</to_markdown> writes this value
back as the payload's C<id>, so a write does not change it; L</to_frontmatter>
and L</to_json_hash> carry L</id> and no key for this one.

=cut

# Every frontmatter key karr models itself. Anything else read from a document
# goes to L</extra> instead of being silently dropped.
my @FRONTMATTER_FIELDS = qw(
  id title status priority created updated started completed
  assignee tags due estimate parent depends_on
  blocked block_reason claimed_by claimed_at class
);
my %IS_FRONTMATTER_FIELD = map { $_ => 1 } @FRONTMATTER_FIELDS;

use constant MAX_SLUG_LENGTH => 50;

# Optional fields are addressed through their predicate everywhere (pick,
# board, list, show, handoff all treat has_X as "is this set"). Clearing one
# by assigning undef would leave the predicate true, so callers must use the
# generated clear_X. This guards the load path: a document that carries an
# explicit null, or a value with no length at all, is normalized back to
# "unset" instead of lingering as has_X-true-but-empty.
#
# The empty case is the interop one. Every optional field here is `omitempty`
# in kanban-md's Go struct, so "absent" and "present but empty" are the same
# state on that side of the boundary -- while on this side Moo's predicate
# calls the second one set. A hand-written or third-party card carrying
# `claimed_by: ""` therefore looked claimed to `board`, blocked a
# require_claim move in `move`/`edit`, printed "Claimed:" with nothing after
# it in `show`, and counted as an engaged card toward karr-foundation's
# auto-block. #59 patched three of those readers one at a time; normalizing
# once here is the same fix for all of them, including the ones nobody has
# written yet (ticket #98).
#
# Emptiness is length, never truth: `0` and `"0"` are one character long and
# have to survive, which is the trap that gave ticket #78 its "body 0" row.
sub BUILD {
  my ($self) = @_;
  for my $attr (qw( assignee due estimate parent claimed_by claimed_at blocked block_reason started completed )) {
    my $clearer = "clear_$attr";
    my $has     = "has_$attr";
    next unless $self->$has;
    my $value = $self->$attr;
    $self->$clearer if !defined $value || !length $value;
  }
  $self->_normalize_lists;
  $self->_normalize_blocked;
}

# The two list-valued fields, guarded here for the same reason the optional
# scalars are cleared above: the parse gate is the only gate. A scalar where
# the list belongs -- `tags: urgent`, `depends_on: 1`, both only writable by
# hand or by a third tool, since every karr write goes through to_frontmatter
# -- used to pass construction and die mid-write at the dereference in
# to_frontmatter, as a raw Perl error carrying a source location (the #77
# class), and on the import path after refs had already started moving, which
# broke serialize_from's all-or-nothing promise (#70). A field whose whole
# meaning is "a list" refuses a single value as a usage error at parse time,
# where from_file can still name the file (ticket #125).
#
# An empty or null value is not a scalar value. Every list field is `omitempty`
# in kanban-md's Go struct, so "present but empty" is the same state as
# "absent" (the #98 rule) and loads as the empty list.
sub _normalize_lists {
  my ($self) = @_;
  for my $attr (qw( tags depends_on )) {
    my $value = $self->$attr;
    next if ref $value eq 'ARRAY';
    if ( !defined $value || ( !ref $value && !length $value ) ) {
      $self->$attr([]);
      next;
    }
    die "Frontmatter field '$attr' must be a list"
      . ( ref $value ? '' : ', not a single value' ) . "\n";
  }
}

# karr up to 0.402 stored the blocking *reason* in `blocked` as free text;
# kanban-md has always had `blocked: bool` plus `block_reason: string`, and its
# YAML decoder refuses a string there outright ("cannot unmarshal !!str into
# bool" -- the task then vanishes from its board). This pulls a legacy document
# into the kanban-md shape on read, which is why no migration command is needed:
# the next write of that task emits the new shape (ticket #58).
#
# The invariant everything downstream relies on: has_blocked is true if and only
# if the task is blocked. "Blocked but false" is not representable, matching the
# `omitempty` on kanban-md's Blocked field.
sub _normalize_blocked {
  my ($self) = @_;
  return unless $self->has_blocked;
  my $raw = $self->blocked;

  # A boolean object from some other YAML loader.
  return $self->_set_blocked_flag($raw) if ref $raw;

  # YAML::XS loads `blocked: false` as the empty string, so this covers the
  # honest boolean false as well as an explicitly empty value.
  return $self->_set_blocked_flag(0) if !length $raw;

  my $bool = eval { App::karr::Config->parse_bool($raw) };
  return $self->_set_blocked_flag($bool) if defined $bool;

  # Not a boolean spelling, so it is a legacy reason string.
  $self->_set_blocked_flag(1);
  $self->block_reason($raw) unless $self->has_block_reason;
  return;
}

# Note the asymmetry with L</unblock>: a document that says `blocked: false`
# while still carrying a `block_reason` keeps that reason, because dropping it
# would be exactly the silent frontmatter deletion of ticket #69. Only an
# explicit unblock throws the reason away.
sub _set_blocked_flag {
  my ( $self, $value ) = @_;
  return $value ? $self->blocked(!!1) : $self->clear_blocked;
}

sub block {
  my ( $self, $reason ) = @_;
  $self->blocked(!!1);
  if ( defined $reason && length $reason ) {
    $self->block_reason($reason);
  } else {
    $self->clear_block_reason;
  }
  return $self;
}

=method block

  $task->block('waiting on the upstream API');
  $task->block;   # blocked, no reason recorded

Marks the task blocked and records the optional reason, keeping C<blocked> and
C<block_reason> consistent. This is the only supported way to set them: writing
C<< $task->blocked($reason) >> is what ticket #58 was about.

=cut

sub unblock {
  my ($self) = @_;
  $self->clear_blocked;
  $self->clear_block_reason;
  return $self;
}

=method unblock

  $task->unblock;

Clears the blocked flag and any reason with it.

=cut

# kanban-md's AppendBody (internal/board/mutate.go:571): the trailing newlines
# come off the existing body and the two halves are joined with a blank line.
# karr joined with a single "\n" until ticket #238, and Markdown folds a single
# newline into a space -- so every note appended by `karr edit -a` or
# `karr handoff --note` was rendered into the paragraph above it, and a card
# that collected notes over a session ended up as one block.
#
# Emptiness is measured *after* the trim, which is where this parts company with
# the reference: Go tests `existing != ""` first, so a body that is nothing but
# newlines still gets the separator and comes back with a leading blank line.
# That body cannot arrive from the board -- _parse_content strips trailing
# newlines, the normal form ticket #78 settled -- but it can arrive from a
# caller in process, and "an empty body gains no separator" is the whole point
# of the branch. Only newlines are trimmed, never other whitespace: an indented
# last line is content.
#
# length, not truth, on the trimmed body: appending to a body of "0" must
# preserve it (ticket #78).
sub append_body {
  my ( $self, $text, $timestamp ) = @_;
  # The handoff form, deliberately not kanban-md's: karr writes every stamp in
  # UTC (App::karr::Role::ClaimTimeout says why), and `[[2006-01-02]]` is
  # wiki-link syntax that means nothing here. Opt-in at both call sites -- an
  # inline prefix would turn `-a "## Findings"` into a line that is no longer a
  # heading, so it cannot be forced on every append.
  $text = gmtime->strftime('%Y-%m-%d %H:%M') . ' ' . $text if $timestamp;
  my $body = defined $self->body ? $self->body : '';
  $body =~ s/\n+\z//;
  $self->body( length $body ? $body . "\n\n" . $text : $text );
  return $self;
}

=method append_body

  $task->append_body('Waiting for review');
  $task->append_body('Handed off', 1);   # prefixed with the current UTC time

Appends C<$text> to the body as a paragraph of its own, separated from the
existing text by one blank line, and returns the task. Trailing newlines on the
existing body are trimmed first, so repeated appends never accumulate blank
lines; a body that is empty (or nothing but newlines) gains no separator, so an
appended note never starts with one. With a true second argument the text is
prefixed inline with the current UTC time as C<YYYY-MM-DD HH:MM>, the form
C<karr handoff --note --timestamp> writes.

This is the one implementation behind C<karr edit --append-body> and
C<karr handoff --note> (ticket #238); they had a copy each, joined with a
single newline, which Markdown renders as a continuation of the previous line.

=cut

sub update_timestamps {
  my ( $self, $old_status, $new_status, $first_status, $config ) = @_;
  my $now = gmtime->datetime . 'Z';

  # Called on the class, is_terminal_status answers for the default board --
  # the literal `done` and `archived`. That is all this method could ever ask
  # before the last #67 leftover fell, so a board whose final column is named
  # anything else recorded no completion at all: `karr move 1 shipped` stamped
  # `started` and left `completed` unset for ever, and every reader built on
  # it (metrics, context's recently-completed) saw an empty set. Hand the
  # board's own App::karr::Config in and its statuses decide instead.
  $config //= 'App::karr::Config';

  # First move out of the board's first status starts the clock, and never
  # restarts it.
  if ( !$self->has_started
    && defined $first_status
    && defined $old_status
    && $old_status eq $first_status
    && $new_status ne $first_status )
  {
    $self->started($now);
  }

  if ( $config->is_terminal_status($new_status) ) {
    $self->completed($now) unless $self->has_completed;
    # A task dragged straight to done never passed through in-progress, so it
    # has no start; without this its cycle time would be unmeasurable.
    $self->started($now) unless $self->has_started;
  } elsif ( defined $old_status
    && $config->is_terminal_status($old_status) )
  {
    # Reopening. `started` is deliberately kept: the work did begin then.
    $self->clear_completed;
  }

  return $self;
}

=method update_timestamps

  $task->update_timestamps( $old_status, $new_status, $first_status, $config );

Maintains C<started> and C<completed> across a status transition, the single
place that logic lives (kanban-md keeps it in F<internal/task/lifecycle.go>).
C<$first_status> is the board's first configured status; pass C<undef> when the
caller has no config to hand and only the terminal-status rules should apply.

C<$config> is the board's L<App::karr::Config>, and it decides which statuses
are terminal. Omit it and the default board's C<done>/C<archived> pair decides,
which is wrong for any board that names its final column something else -- on
such a board nothing is ever stamped C<completed> (a leftover from ticket #67).
Every caller that has a config in hand should pass it.

Both stamps are full C<YYYY-MM-DDTHH:MM:SSZ> timestamps like C<created> and
C<updated>. Before ticket #68 C<started> was a bare date, which is useless for
the cycle-time arithmetic C<karr metrics> is meant to do.

One deliberate difference from kanban-md: it re-stamps C<completed> on B<every>
move into a terminal status, so C<done> -> C<archived> overwrites the real
completion time. karr sets C<completed> only when it is not already set, so
archiving a finished task keeps the date it was actually finished.

=cut

sub slug {
  my ($self) = @_;
  my $slug = lc($self->title);
  $slug =~ s/[^a-z0-9]+/-/g;
  $slug =~ s/^-|-$//g;
  return $slug if length($slug) <= MAX_SLUG_LENGTH;

  # Truncate on a word boundary the way kanban-md's GenerateSlug does
  # (internal/task/slug.go): cutting mid-word backs up to the last dash, and a
  # cut that already landed on one keeps the whole final word. A hard cut at 50
  # gave the same task two different filenames in a shared tasks/ directory.
  my $truncated = substr( $slug, 0, MAX_SLUG_LENGTH );
  if ( substr( $slug, MAX_SLUG_LENGTH, 1 ) ne '-' ) {
    my $idx = rindex( $truncated, '-' );
    $truncated = substr( $truncated, 0, $idx ) if $idx > 0;
  }
  $truncated =~ s/-+\z//;
  return $truncated;
}

=method slug

  my $slug = $task->slug;

Lowercases the title, collapses everything that is not C<[a-z0-9]> to a
single dash, and trims leading/trailing dashes, truncating on a word
boundary at 50 characters the way kanban-md's C<GenerateSlug> does. Used by
L</filename> to build the on-disk name; not stored anywhere itself, so a
title edit changes the slug -- and so the filename -- on the next L</save>.

=cut

sub filename {
  my ($self) = @_;
  return sprintf('%03d-%s.md', $self->id, $self->slug);
}

=method filename

  my $name = $task->filename;   # '007-fix-login-bug.md'

Returns the on-disk filename this task would use in a materialized file
view: the id zero-padded to three digits, a dash, and L</slug>, matching
kanban-md's own C<^(\d+)-> naming convention. Used by L</save> when writing
into a directory rather than to an already-known L</file_path>.

=cut

sub to_frontmatter {
  my ($self) = @_;
  # Passthrough keys form the base so a modelled field always wins the slot it
  # owns, and so a field that has since been cleared cannot be resurrected by a
  # stale copy in extra.
  my %fm = %{ $self->extra };
  delete @fm{@FRONTMATTER_FIELDS};

  %fm = (
    %fm,
    id       => $self->id,
    title    => $self->title,
    status   => $self->status,
    priority => $self->priority,
    created  => $self->created,
    updated  => $self->updated,
    class    => $self->class,
  );
  $fm{assignee}     = $self->assignee     if $self->has_assignee;
  $fm{tags}         = $self->tags         if @{$self->tags};
  $fm{due}          = $self->due          if $self->has_due;
  $fm{estimate}     = $self->estimate     if $self->has_estimate;
  $fm{parent}       = $self->parent       if $self->has_parent;
  $fm{depends_on}   = $self->depends_on   if @{$self->depends_on};
  $fm{claimed_by}   = $self->claimed_by   if $self->has_claimed_by;
  $fm{claimed_at}   = $self->claimed_at   if $self->has_claimed_at;
  if ( $self->has_blocked ) {
    # The flag block() and the read-time migration leave here is Perl's !!1:
    # before perl 5.36 a plain 1, which YAML::XS writes as `blocked: 1` --
    # go-yaml will not read that into kanban-md's bool and skips the file --
    # and JSON::PP as the string "1". A boolean object is `true` in both.
    my $blocked = $self->blocked;
    $fm{blocked} = $blocked eq '1' ? JSON::MaybeXS::true() : $blocked;
  }
  $fm{block_reason} = $self->block_reason if $self->has_block_reason;
  $fm{started}      = $self->started      if $self->has_started;
  $fm{completed}    = $self->completed    if $self->has_completed;
  return \%fm;
}

=method to_frontmatter

  my $fm = $task->to_frontmatter;

Returns the task as a plain hash reference in kanban-md's frontmatter shape:
C<id>, C<title>, C<status>, C<priority>, C<created>, C<updated>, and C<class>
are always present, every other modelled field (C<assignee>, C<due>,
C<claimed_by>, and so on) only when its predicate is true, and whatever is
left in L</extra> fills in the rest verbatim.

This is the one place karr and kanban-md agree on what a frontmatter document
looks like. C<to_markdown> feeds the result straight to L<YAML::XS> for the
on-disk and ref form; L</to_json_hash> layers a C<body> key and a real JSON
boolean for C<blocked> on top of it for C<--json> output; C<karr board --json>
uses it directly, which is why a board column carries no card bodies. The
C<blocked> flag is a boolean object (C<JSON::MaybeXS::true>) rather than Perl's
C<!!1>, so it is C<true> in YAML and JSON alike on every perl -- before 5.36,
C<!!1> is a plain C<1>.

A modelled field always wins the slot it owns, and a field that has since
been cleared cannot be resurrected by a stale copy in C<extra> either --
every key karr models is stripped out of C<extra> before the modelled values
are laid on top of what remains.

=cut

=method to_json_hash

  my $data = $task->to_json_hash;

Returns the task as a plain hash reference ready for JSON encoding: the
frontmatter fields from L</to_frontmatter> plus a C<body> key when the task has
a non-empty body. Used by every command that emits whole tasks as C<--json>:
C<show>, C<list>, C<pick>, C<handoff>, C<materialize>, and C<import>. C<list>
joined that set late -- it built its payload from L</to_frontmatter> alone and
therefore dropped every body until ticket #129.

C<blocked> comes back as a JSON boolean, so an agent parsing C<--json> sees the
same C<true> kanban-md emits and never the free-text reason it used to get
there (ticket #58). A body of C<"0"> is included, because emptiness is tested by
length and not by truth (ticket #78).

C<id>, C<parent> and the entries of C<depends_on> come back as numbers, so they
are numbers in the JSON whichever backend L<JSON::MaybeXS> picked. They are
copies: the task and its C<depends_on> array stay as they were. A value that is
not a plain decimal integer is passed through unchanged.

=cut

sub to_json_hash {
  my ($self) = @_;
  my $data = $self->to_frontmatter;
  # to_frontmatter only ever puts a true value here, and it has to become a
  # real JSON boolean rather than a Perl one: an older JSON backend would
  # encode Perl's !!1 as the number 1.
  $data->{blocked} = JSON::MaybeXS::true() if exists $data->{blocked};
  $data->{body} = $self->body if defined $self->body && length $self->body;
  for my $key (qw( id parent )) {
    $data->{$key} = $self->_json_integer( $data->{$key} ) if exists $data->{$key};
  }
  # A new array: to_frontmatter hands out the task's own.
  $data->{depends_on} =
    [ map { $self->_json_integer($_) } @{ $data->{depends_on} } ]
    if exists $data->{depends_on};
  return $data;
}

# YAML::XS loads an integer with a string value beside it, and JSON::MaybeXS
# may sit on a backend that writes such a scalar as a string. The sum is a new
# scalar holding the number alone. Only a plain decimal is converted: anything
# else a hand-edited card holds goes out as written, neither warned about nor
# turned into 0.
sub _json_integer {
  my ( $self, $value ) = @_;
  return $value
    unless defined $value && !ref $value
    && $value =~ /\A(?:0|[1-9][0-9]{0,17})\z/;
  return $value + 0;
}

sub to_markdown {
  my ($self) = @_;
  my $fm = $self->to_frontmatter;
  # The id a card was found under comes from its ref (k464). What the payload
  # says its id is goes back as it was read: nothing here decides to rewrite it.
  $fm->{id} = $self->frontmatter_id if $self->has_frontmatter_id;
  my $yaml = do {
    # JSON::PP is YAML::XS's mode name for "dump JSON::PP::Boolean as a real
    # YAML boolean": the blocked flag to_frontmatter hands over is one.
    local $YAML::XS::Boolean = 'JSON::PP';
    yaml_dump($fm);
  };
  $yaml =~ s/\A---\n//;
  my $md = "---\n${yaml}---\n";
  my $body = $self->body;
  if ( defined $body && length $body ) {
    $md .= "\n" . $body;
    # kanban-md's Write terminates the body only when it is not already
    # terminated (internal/task/file.go); matching it keeps a document karr
    # rewrites byte-identical to the one kanban-md would have written.
    $md .= "\n" unless $body =~ /\n\z/;
  }
  return $md;
}

=method to_markdown

  my $text = $task->to_markdown;

Renders the task as the Markdown-plus-YAML-frontmatter document stored in
C<refs/karr/tasks/*/data> and written by L</save>: L</to_frontmatter> dumped
as YAML between C<---> delimiters, followed by the body. The body is
terminated with a single trailing newline, added only when it does not
already end in one, to match kanban-md's own writer byte-for-byte. On a card
with a L</frontmatter_id> the document's C<id> is that value, not L</id>.

=cut

# One card, one line. The format is `list --compact`'s, and it lives here
# rather than in that command because `show --compact` prints the same line
# (#254) and two commands spelling one printf out separately is how two
# renderings of the same thing start to drift. Callers add the newline.
#
# Fixed-width on the two fields whose width is bounded, free on the one whose
# width is not: the id column pads to four so short and long ids stay aligned
# and a five-digit board simply widens the row, and the status is
# right-aligned to the width of the longest default status name. The title is
# printed as it stands, never truncated -- what a compact rendering saves is
# lines, not the content of a line.
sub compact_line {
  my ($self) = @_;
  return sprintf '#%-4u %10s %s', $self->id, $self->status, $self->title;
}

=method compact_line

  print $task->compact_line . "\n";

Renders the task as the single line C<karr list --compact> and
C<karr show --compact> print for it -- id, status, title -- with no trailing
newline.

=cut

# The one place that decides whether a text is a card: from_string, from_file,
# stamped_by_load and for_claim_check all come through here, so the reader and
# the claim check cannot disagree about what a frontmatter block is (k502).
#
# Read through are the three things an editor or a checkout under Windows does
# to a file without anyone meaning to change it, none of which can be taken
# for anything else:
#
#   * one byte order mark in front of the opening `---`;
#   * CRLF line ends, in the frontmatter and in the body;
#   * spaces and tabs after the opening or the closing `---`.
#
# Not read through, and "Invalid task format" as before:
#
#   * CR-only line ends. No tool in use writes them, and YAML reads a bare CR
#     inside a value as a line break ("agent<CR>a" is "agent a"), so taking
#     them for line ends would change values;
#   * a blank line or any other text in front of the opening `---`. A file
#     that does not start with the frontmatter marker is no card by the
#     kanban-md format, and guessing there turns any Markdown file into one.
#
# kanban-md's splitFrontmatter (internal/task/file.go) takes none of the three:
# it wants "---\n" as the first four bytes and "\n---\n" to close. It is the
# stricter reader of the same format: a card it does not read for its line
# ends is one karr reads, and writes back in the form both read.
sub _parse_content {
  my ($class, $content) = @_;
  # The mark is U+FEFF -- the octets were decoded at the edge, by
  # App::karr::Encoding or by Path::Tiny -- or its three bytes where a ref blob
  # was no valid UTF-8 and App::karr::Encoding/from_octets handed it through
  # as it was. One of them: a second one is text in front of the delimiter.
  $content =~ s/\A(?:\x{FEFF}|\xEF\xBB\xBF)//;
  # A CR belongs to the line end where it stands directly in front of the LF,
  # or at the very end, where App::karr::Git's ref reader has chomped the LF
  # off a CRLF. Any number of them: CR CR LF is what a second text-mode write
  # under Windows makes of a CRLF, and the claim check has read it as a line
  # end since k465. A CR anywhere else ends no line and stays a character.
  $content =~ s/\r+$//mg if index( $content, "\r" ) >= 0;
  # The closing delimiter is anchored to the start of a line (/m), the way
  # kanban-md's splitFrontmatter scans for a literal "\n---\n". Without the
  # anchor a frontmatter value that merely *ends* in "---" -- `blocked:
  # waiting ---`, which YAML::XS dumps unquoted -- terminated the frontmatter
  # mid-line, and the truncated document then failed Task->new with "Missing
  # required arguments: id, title". Every command that loads the board hit it,
  # `delete` included, so the board could not be repaired with karr at all
  # (ticket #52).
  my ($yaml, $body) = $content =~ m{\A---[ \t]*\n(.+?)^---[ \t]*(?:\n(.*))?\z}ms
    or die "Invalid task format\n";
  $body //= '';
  $body =~ s/^\n//;
  # Every trailing newline, not one. The file path and the ref path disagreed
  # otherwise: App::karr::Git::read_ref_with_oid chomps the blob before the
  # document reaches us, so a single strip here left the ref round trip one
  # newline shorter than the file round trip, and a body ending in blank lines
  # lost one of them per save (ticket #78). Stripping greedily makes both paths
  # agree on the same normal form -- a karr body never ends in a newline.
  $body =~ s/\n+\z//;
  return (yaml_load($yaml), $body);
}

# Split a parsed frontmatter hash into constructor arguments and passthrough
# keys. Moo drops unknown constructor arguments without a word, so anything not
# separated out here is deleted from the board on the next write (ticket #69).
sub _split_frontmatter {
  my ($class, $fm) = @_;
  my ( %args, %extra );
  for my $key ( keys %$fm ) {
    if ( $IS_FRONTMATTER_FIELD{$key} ) {
      $args{$key} = $fm->{$key};
    } else {
      $extra{$key} = $fm->{$key};
    }
  }
  return ( \%args, \%extra );
}

sub from_string {
  my ($class, $content, %opt) = @_;
  my ($fm, $body) = $class->_parse_content($content);
  # repair_frontmatter is set by App::karr::Git::task_from_ref for a board
  # written before refs/karr/meta/encoding existed. Only the frontmatter is
  # repaired: it went through YAML::XS::Dump, which encoded the already-encoded
  # octets a second time. The body was concatenated onto the document verbatim
  # and is single-encoded, so touching it would corrupt it (ticket #53).
  $fm = repair_mojibake($fm) if $opt{repair_frontmatter};
  my ( $args, $extra ) = $class->_split_frontmatter($fm);
  # The ref a card was read from is its identity (k464). A frontmatter that
  # names another id used to win, so `delete 7` on a card at ref 7 saying
  # `id: 2` removed card 2, and a write to it went to ref 2. The frontmatter's
  # own value is kept beside the id for to_markdown. A document with no id key
  # at all names no usable id either, like `id: ~`, and is the card its ref
  # says under the same rule (k465); with no ref it still fails in the
  # constructor.
  if ( defined $opt{ref_id}
    && !( defined $args->{id} && $args->{id} eq $opt{ref_id} ) ) {
    $args->{frontmatter_id} = $args->{id};
    # Cut out of the ref name it is a string, and the payloads that hand out
    # ->id as it is (delete, move, ...) would print "7" under --json.
    $args->{id}             = $class->_json_integer( $opt{ref_id} );
  }
  return $class->new(%$args, extra => $extra, body => $body);
}

=method from_string

  my $task = App::karr::Task->from_string($markdown_content);
  my $task = App::karr::Task->from_string($markdown_content, repair_frontmatter => 1);
  my $task = App::karr::Task->from_string($markdown_content, ref_id => 7);

Parses a Markdown-plus-YAML-frontmatter document (the same shape
L</to_markdown> writes) into a new task object. Dies with C<Invalid task
format> when the document has no frontmatter block. Frontmatter keys the
class does not model are kept on L</extra> rather than dropped (ticket #69).

The frontmatter block opens with C<---> on the first line of the document and
closes with the next line that starts with C<--->. Three things an editor or a
checkout under Windows does to a file, without anyone meaning to change it, are
read through, because none of them can be taken for anything else (k502):

=over 4

=item *

lines that end in CRLF, in the frontmatter and in the body. Any CRs directly in
front of an LF belong to the line end, and so do CRs at the very end of the
document;

=item *

one byte order mark in front of the opening C<--->;

=item *

spaces and tabs after the opening or the closing C<--->.

=back

Such a document is the same task as its LF twin: every frontmatter value and
the body come out with LF line ends and without the mark. Reading writes
nothing. What karr writes when the task is changed is what L</to_markdown>
writes for every task -- LF, no mark, nothing after a C<---> -- so a CRLF card
is an LF card after its first edit.

Two things are not read through, and die with C<Invalid task format> as any
text without a frontmatter block does. CR-only line ends: no tool in use writes
them, and YAML reads a bare CR inside a value as a line break, so taking them
for line ends would change values. A blank line or any other text in front of
the opening C<--->: a document that does not start with the frontmatter marker
is no card in the kanban-md format, and guessing there would make a card of any
Markdown file. A CR that ends no line stays in the body as a character.

kanban-md itself takes none of the three: it reads C<---> directly followed by
LF and nothing else. It is the stricter reader of the same format: a card it
does not read for its line ends is read here, and is written back in the form
both read.

L</from_file>, L</stamped_by_load> and L</for_claim_check> read a document
through the same code, so all four agree on what a frontmatter block is.

C<repair_frontmatter> is for a board written before C<refs/karr/meta/encoding>
existed: only the frontmatter -- not the body -- went through L<YAML::XS>
twice and needs L<App::karr::Encoding/repair_mojibake> run over it once to
undo the double encoding. Set by
L<App::karr::Git/task_from_ref> from the board's own
encoding-version check; nothing else should need to pass it (ticket #53).

C<ref_id> is the id of the ref the document was read from
(C<refs/karr/tasks/ID/data>), and it is the task's L</id> whatever the
frontmatter says: when the frontmatter names another one, that value goes to
L</frontmatter_id> instead (k464). An id taken from the ref is held as a number,
so that C<--json> prints it as one. A frontmatter with no C<id> key at all is
treated like one saying C<id: ~> (k465). L<App::karr::Git/task_from_ref> passes it
for every card read from the board; without it the frontmatter's C<id> is the
id, which is what a caller with a bare document and no ref wants.

=cut

# The fields a load stamps with its own time where the document carries none:
# the attribute defaults of created and updated. Every other default is the
# same value at every load.
my @STAMPED_BY_LOAD = qw( created updated );

sub stamped_by_load {
  my ( $class, $content ) = @_;
  my ($fm) = $class->_parse_content($content);
  return grep { !exists $fm->{$_} } @STAMPED_BY_LOAD;
}

=method stamped_by_load

  my @fields = App::karr::Task->stamped_by_load($markdown_content);

The fields of a document L</from_string> reads that it would stamp with the
time of the load, because the frontmatter carries no such key: C<created>,
C<updated>, both or neither. On a task loaded from that document those values
say when it was loaded and nothing about the card, and differ from one load to
the next. Every other field a load fills in is the same at every load. A key
that is there with no value is not in the list: it is loaded as it stands.
Dies where L</from_string> dies on the frontmatter block. Reads only.

=cut

sub copy_with {
  my ( $self, %values ) = @_;
  return ref($self)->new( %$self, %values );
}

=method copy_with

  my $copy = $task->copy_with( created => $stamp, updated => $stamp );

A new task holding what this one holds, except the fields given -- the way to a
task with another C<created>, which has no writer. The task itself is not
changed. The copy shares its list values and L</extra> with it and is meant for
reading; L<App::karr::BoardStore/serialize_from> compares with one.

=cut

# What the claim rule can be asked about when the document is no task. "Does
# not construct" is wider than "says nothing": a frontmatter that parses and
# carries `tags: urgent` is no card, and names who holds it all the same, so
# `karr delete` removing it unasked went past the one rule a claim stands for
# (k465). The object carries the three fields
# App::karr::Role::ClaimTimeout/check_claim reads and goes through the same
# constructor -- an empty claimed_by is cleared by BUILD here as on every card
# -- so there is one claim rule and this is only what it is handed. Nothing
# else is taken over: the field that made the document no task stays out,
# which is why this one constructs.
#
# Each of the three is taken only where it is a plain value. A claimed_by that
# is a list or a mapping names no holder anybody could pass as --claim, and no
# command can release a card it cannot read, so with no stamp beside it the
# card could never be deleted again: it is no claim that can be read. A status
# that is no plain value is the class default, which is no terminal status,
# and a claimed_at that is none is no stamp -- a holder that can be read keeps
# the card in both cases.
#
# Same split and same repair as from_string, and the same frontmatter block:
# what _parse_content takes for one is what this reads, and a text it refuses
# -- CR-only line ends, anything in front of the opening `---` -- holds no
# claim here either. The two had a set each for as long as this one read CRLF
# and a byte order mark and the parser did not (k465 to k502), and a card with
# a space after its opening `---` was then read by neither, so any agent could
# delete it past a fresh claim. A document with no frontmatter block, YAML that
# does not parse or a frontmatter that is no mapping gives nothing: the raw
# text is not searched for a claim. Nothing is thrown either, whatever the
# frontmatter holds: this runs on the way to deleting a card precisely because
# it is broken.
sub for_claim_check {
  my ($class, $content, %opt) = @_;
  local $@;
  return eval {
    my ($fm) = $class->_parse_content($content);
    return unless ref $fm eq 'HASH';
    $fm = repair_mojibake($fm) if $opt{repair_frontmatter};
    $class->new(
      id    => $class->_json_integer( $opt{ref_id} ),
      title => '',
      map { defined $fm->{$_} && !ref $fm->{$_} ? ( $_ => $fm->{$_} ) : () }
        qw( status claimed_by claimed_at ),
    );
  } || ();
}

=method for_claim_check

  my $claim = App::karr::Task->for_claim_check($markdown_content, ref_id => 7);

For a document L</from_string> refuses: an object carrying C<ref_id> as its
L</id> and the C<status>, C<claimed_by> and C<claimed_at> of the frontmatter,
so that L<App::karr::Role::ClaimTimeout/check_claim> applies to a card that
cannot be read what it applies to every other (k465). Each of the three is
taken only where it is a plain value: a C<claimed_by> that is a list or a
mapping is no claim, a C<status> that is one is the class default, a
C<claimed_at> that is one is no stamp. What counts as a frontmatter block is
what counts as one for L</from_string>, decided in the same place: CRLF line
ends, a byte order mark and spaces after a C<---> are read through by both,
and a text L</from_string> refuses as C<Invalid task format> holds no claim
here (k502). Returns nothing where there is no frontmatter mapping to read --
no frontmatter block, YAML that does not parse, a frontmatter that is a list
or a single value -- and never dies. C<repair_frontmatter> is
L</from_string>'s.

The object is for that check and nothing else: its title is empty, every other
field is the class default, and it must not be written or shown.
L<App::karr::Git/task_or_unreadable> is the caller.

=cut

sub from_file {
  my ($class, $file) = @_;
  $file = path($file);
  # Every failure names the file. `karr import` parses a whole directory in one
  # go, and a bare "Invalid task format" -- which is also what a card with
  # CR-only line ends or with text in front of its opening `---` gets, see
  # _parse_content -- left the user to guess which card it came from (ticket
  # #70).
  my $task = eval {
    my ($fm, $body) = $class->_parse_content($file->slurp_utf8);
    my ( $args, $extra ) = $class->_split_frontmatter($fm);
    $class->new(%$args, extra => $extra, body => $body, file_path => $file);
  };
  return $task if $task;
  my $why = $@ || 'unknown error';
  chomp $why;
  # Moo's "Missing required arguments: id, title" carries an "at <file> line N"
  # pointing into generated constructor code, which only buries the filename
  # that matters.
  $why =~ s/ at .+ line \d+\.?\z//s;
  die "$why ($file)\n";
}

=method from_file

  my $task = App::karr::Task->from_file('/path/to/007-fix-login-bug.md');

Reads C<$file>, parses it the same way L</from_string> does -- CRLF line ends
and a byte order mark included -- and sets
L</file_path> to it so a later L</save> with no directory argument rewrites
the same file. Every failure -- an unparseable document, a missing required
field -- dies with the file path appended, stripping Moo's own "at ... line
N" suffix first so the message names the file that is wrong instead of a
line in generated constructor code (ticket #70). Used by C<karr import> to
read a whole kanban-md-style F<tasks/> directory, one file at a time.

=cut

sub save {
  my ($self, $dir) = @_;
  croak "Task has no file_path; ref-backed tasks must be persisted via BoardStore/save_task"
    if !$dir && !$self->has_file_path;
  my $file = $dir ? path($dir)->child($self->filename) : path($self->file_path);
  $file->spew_utf8($self->to_markdown);
  $self->file_path($file);
  return $file;
}

=method save

  $task->save($dir);   # write as $dir/NNN-slug.md, using the current slug
  $task->save;          # rewrite the file this task was loaded from

Writes L</to_markdown> to disk and records the file written as
L</file_path>. Given C<$dir>, the filename is derived fresh from the current
L</slug> (so a renamed task moves to a new filename, and can leave the old
one behind -- callers that materialize a whole board sweep stale files
separately; see L<App::karr::BoardStore/materialize_to>). With no C<$dir>,
rewrites L</file_path> as it stands, so a task loaded via L</from_file> saves
back to the same name it was read from even after a rename.

Dies -- C<Task has no file_path; ref-backed tasks must be persisted via
BoardStore/save_task> -- when called with no C<$dir> on a task that has never
had a L</file_path>, i.e. every task that lives only in C<refs/karr/*> and was
never materialized to a file. This is deliberate: the canonical write path
for such a task is L<App::karr::BoardStore/save_task>, and a silent no-op or
an implicit directory guess here would let a card go unwritten instead of
failing loudly (ticket #77).

=cut

1;
