# ABSTRACT: Ref-backed board storage for karr

package App::karr::BoardStore;
our $VERSION = '0.701';
use Moo;
use Path::Tiny qw( path );
use YAML::XS qw( LoadFile );
use Time::Piece;
use App::karr::Config;
use App::karr::Task;
use App::karr::Error qw( command_hint user_error clean_error );
use App::karr::Encoding qw( yaml_dump );

has git => (
    is       => 'ro',
    required => 1,
);

=attr git

The L<App::karr::Git> instance this store reads and writes board refs
through. Required.

=cut

=head1 SYNOPSIS

    my $store = App::karr::BoardStore->new( git => $git );
    my $config = $store->load_config;
    my $id = $store->allocate_next_id;
    my @tasks = $store->load_tasks;

=head1 DESCRIPTION

L<App::karr::BoardStore> treats C<refs/karr/*> as the canonical board state.
It can merge sparse config overrides with code defaults, allocate numeric task
ids through a dedicated metadata ref, and materialize or serialize temporary
board views for command handlers that still work with files internally.

=head1 SEE ALSO

L<karr>, L<App::karr>, L<App::karr::Git>, L<App::karr::Task>,
L<App::karr::Config>

=cut

sub board_exists {
    my ($self) = @_;
    return $self->git->ref_exists('refs/karr/config');
}

=method board_exists

True when this repository holds an initialized board, which means exactly one
thing: C<refs/karr/config> is there. It used to accept C<refs/karr/meta/next-id>
on its own as well, and that is how a stray C<karr create> in the wrong
directory produced a board that C<karr init> then refused to touch for good --
the half-board counted as existing, so the name, the statuses and the
board could never be completed (#62).

    my $whole = $store->board_exists;

Callers state the refusal through L<App::karr::Role::BoardDiscovery/require_board>
rather than testing this themselves: a repository that fails this check may
still hold a half-board's tasks, and the two cases need different words (#133).

=cut

sub has_board_refs {
    my ($self) = @_;
    my @refs = $self->list_karr_refs;
    return @refs ? 1 : 0;
}

=method has_board_refs

True when anything at all lives under C<refs/karr/>, initialized board or not.
This is the question the commands that clean up or read raw refs
(C<backup>, C<destroy>, C<materialize>, C<repair>) actually have: refusing them
on a half-board would strand the refs a pre-fix karr already left behind, with
no way to remove them from inside karr.

    my $anything_here = $store->has_board_refs;

=cut

sub load_config_overrides {
    my ($self) = @_;
    my $data = $self->git->read_config_ref;
    return ref $data eq 'HASH' ? $data : {};
}

=method load_config_overrides

Returns the board's raw config overrides -- whatever C<refs/karr/config>
currently holds, decoded but not merged with the code defaults. A board with
no config ref yet, or one whose ref does not decode to a mapping, answers
C<{}> rather than C<undef> or dying.

    my $overrides = $store->load_config_overrides;   # sparse, not effective

This is the input L</load_config> merges over
L<App::karr::Config/default_config>; see that method for the merged result,
and L</effective_config> for its cached form.

=cut

sub load_config {
    my ($self) = @_;
    return App::karr::Config->effective_config( $self->load_config_overrides );
}

=method load_config

Reads L</load_config_overrides> and merges them over the code defaults via
L<App::karr::Config/effective_config>, returning a plain hash reference --
not a blessed L<App::karr::Config> object. Every call re-reads the config
ref; L</effective_config> is the cached wrapper most callers want instead.

    my $ec = $store->load_config;

=cut

sub effective_config {
    my ($self) = @_;
    return $self->{_effective_config} //= $self->load_config;
}

=method effective_config

The board's merged config, cached for the lifetime of this C<$store>
instance. The first call runs L</load_config>; every call after returns the
same hash reference until L</save_config> invalidates the cache. This is the
entry point almost every command and role uses --
C<< App::karr::Config->from_merged( $store->effective_config ) >> is the
standard way to get a queryable L<App::karr::Config> object for the current
board (see L<App::karr::Config/from_merged>).

Not to be confused with the class method
L<App::karr::Config/effective_config>, which does the actual default/override
merge and takes no board at all; this method is the per-store cache built on
top of it.

    my $ec = $store->effective_config;
    my $config = App::karr::Config->from_merged($ec);

=cut

sub all_status_names {
    my ($self) = @_;
    my $ec = $self->effective_config;
    return map { ref $_ ? $_->{name} : $_ } @{$ec->{statuses} // []};
}

=method all_status_names

Returns a list of all status names from the effective config.

    my @statuses = $store->all_status_names;

=cut

sub status_requires_claim {
    my ($self, $status_name) = @_;
    return App::karr::Config->from_merged( $self->effective_config )
        ->status_requires_claim($status_name);
}

=method status_requires_claim

Returns true if the given status requires a claim.

    if ($store->status_requires_claim('in-progress')) {
        # must use --claim to move here
    }

=cut

sub is_terminal_status {
    my ($self, $status_name) = @_;
    # Through the board's own config, not the class default: an imported
    # kanban-md board names its final column whatever it likes (ticket #67).
    return App::karr::Config->from_merged( $self->effective_config )
        ->is_terminal_status($status_name);
}

=method is_terminal_status

Returns true if the status is terminal for this board -- its final configured
status, or C<archived>.

    unless ($store->is_terminal_status($task->status)) {
        # task is still active
    }

=cut

sub is_held_back_status {
    my ($self, $status_name) = @_;
    return App::karr::Config->from_merged( $self->effective_config )
        ->is_held_back_status($status_name);
}

=method is_held_back_status

Returns true if the status is this board's held-back one -- C<backlog>, where
the board has that column (L<App::karr::Config/is_held_back_status>).

    next if $store->is_held_back_status($task->status);   # nobody takes it

=cut

sub foundation_enabled {
    my ($self) = @_;
    return App::karr::Config->from_merged( $self->effective_config )
        ->foundation_enabled;
}

=method foundation_enabled

Returns true when automated agent runs are allowed on this board
(C<foundation.enabled> in C<refs/karr/config>; boards default to enabled).

    unless ($store->foundation_enabled) {
        # karr-foundation skips this board entirely
    }

=cut

sub foundation_reason {
    my ($self) = @_;
    return App::karr::Config->from_merged( $self->effective_config )
        ->foundation_reason;
}

=method foundation_reason

Returns the reason recorded with the disable flag, or undef when none was
given.

    my $why = $store->foundation_reason;

=cut

sub set_foundation_enabled {
    my ( $self, $enabled, $reason ) = @_;
    my $effective = $self->effective_config;
    $effective->{foundation} = {} unless ref $effective->{foundation} eq 'HASH';
    $effective->{foundation}{enabled} = $enabled ? 1 : 0;
    if ( defined $reason && length $reason ) {
        $effective->{foundation}{reason} = $reason;
    } else {
        delete $effective->{foundation}{reason};
    }
    return $self->save_config($effective);
}

=method set_foundation_enabled

Writes the board-level agent switch and its optional reason back into
C<refs/karr/config>. Re-enabling drops the reason, and because C<enabled> then
matches the code default the whole C<foundation> key disappears from the sparse
overrides again.

    $store->set_foundation_enabled( 0, 'abandoned driver' );
    $store->set_foundation_enabled( 1 );

=cut

sub save_config {
    my ( $self, $effective ) = @_;
    # The single write choke point for refs/karr/config, so validating here is
    # what makes `karr config set`, `karr import` and `karr disable` all refuse
    # a broken schema (ticket #78). Callers hand in either a full effective
    # config or the sparse contents of a config.yml, so merge first -- merging
    # an already-effective config with the defaults is a no-op.
    App::karr::Config->validate(
        App::karr::Config->effective_config($effective) );
    my $overrides = _config_overrides($effective);
    delete $self->{_effective_config};  # invalidate cache
    return $self->git->write_config_ref($overrides);
}

# Whether refs/karr/config already says what save_config would store for
# $effective, so that a write would only be another commit with the same
# content (k499). Validates like save_config does: a config that is no board
# config is refused whether or not it would have been written.
sub _holds_config {
    my ( $self, $effective ) = @_;
    App::karr::Config->validate(
        App::karr::Config->effective_config($effective) );
    return 0 unless $self->board_exists;
    # Both with their booleans in the one form a view has them in: the view
    # says `enabled: false` where `karr disable` stored `enabled: 0`, and that
    # is the same config.
    return _same_value(
        map { App::karr::Config->file_view_config( _config_overrides($_) ) }
            $effective, $self->load_config_overrides );
}

=method save_config

Validates a config and writes it back to C<refs/karr/config> as sparse
overrides. C<$effective> may be a full effective config or the sparse
contents of a F<config.yml> -- both are merged over the defaults first (a
no-op for an already-effective config), then validated with
L<App::karr::Config/validate> (dies on a broken schema), then diffed against
L<App::karr::Config/default_config> so only the keys that differ from the
code defaults are actually stored. This is the single write choke point for
the config ref, so every writer (C<karr config set>, C<karr init>, C<karr
disable>/C<karr enable>, C<karr import>) shares one validation gate (ticket
#78).

Invalidates this store's L</effective_config> cache before writing, so the
next read reflects what was just saved.

    $store->save_config($effective);

=cut

sub peek_next_id {
    my ($self) = @_;
    return $self->git->read_next_id_ref;
}

=method peek_next_id

Returns the board's next-id counter as it currently stands, without
allocating or advancing it. Contrast with L</allocate_next_id>, which hands
out the value and moves the counter past it atomically.

    my $next = $store->peek_next_id;

=cut

sub allocate_next_id {
    my ($self) = @_;
    return $self->git->allocate_next_id_ref;
}

=method allocate_next_id

Returns the next free task id and moves the counter past it, atomically. Two
agents running C<karr create> at the same time are guaranteed different ids;
before this was a compare-and-swap they could both be handed the same one and
the second task overwrote the first (#44).

    my $id = $store->allocate_next_id;

=cut

sub set_next_id {
    my ( $self, $next_id ) = @_;
    return $self->git->write_next_id_ref($next_id);
}

=method set_next_id

Writes the next-id counter directly to C<$next_id>, with no compare-and-swap
and no check that the value only moves forward -- callers that need either of
those guarantees provide them themselves (see L</ensure_next_id> and
L</serialize_from>, the only two callers). Prefer L</allocate_next_id> for
ordinary id allocation.

    $store->set_next_id(42);

=cut

sub ensure_next_id {
    my ($self) = @_;
    my ($max) = sort { $b <=> $a } $self->git->list_task_refs;
    my $floor = defined $max ? $max + 1 : 1;

    # A board with no counter yet gets one; a board that already has one only
    # ever moves forward.
    return $self->set_next_id($floor)
        unless $self->git->ref_exists('refs/karr/meta/next-id');
    return 1 if $self->peek_next_id >= $floor;
    return $self->set_next_id($floor);
}

=method ensure_next_id

Seeds the id counter without ever handing out an id that is already taken. On a
fresh board that is C<1>; on a board C<init> is completing rather than creating
it is one past the highest task ref, and an existing counter that is already
further ahead is left alone. C<init> used to write C<1> unconditionally, which
on a half-board (see L</board_exists>) meant the next C<karr create> reused id 1
and overwrote the task that was already there.

    $store->ensure_next_id;

=cut

sub stamp_encoding_version {
    my ($self) = @_;
    return $self->git->write_encoding_version;
}

=method stamp_encoding_version

Records in C<refs/karr/meta/encoding> that this board's payloads follow the
current character-encoding contract, so nothing reading it applies the
legacy-mojibake repair (see L<App::karr::Encoding>).

    $store->stamp_encoding_version;

The claim covers every ref under C<refs/karr/>, so only a caller that can
vouch for all of them may make it: C<karr repair --yes>, which rewrites them,
and the two board-birth paths -- C<karr init> and L</serialize_from> -- but
in their case B<only> when the board really was born there, i.e. when nothing
lived under C<refs/karr/> beforehand. Neither may stamp a board it is merely
adding to: the refs it did not write may be a 0.402 board's double-encoded
ones, and the marker would silently turn off the repair that still reads them
correctly, while making C<karr repair> report the board as up to date (#132).

=cut

sub board_id {
    my ($self) = @_;
    return $self->git->read_board_id_ref;
}

=method board_id

The board's identity from C<refs/karr/meta/board-id>, or undef when the board
predates identities (or does not exist). The id is what a pull compares
against the remote's to tell "this board, changed" apart from "a different
board entirely" (#95).

    my $id = $store->board_id;

=cut

sub ensure_board_id {
    my ($self) = @_;
    return $self->git->ensure_board_id_ref;
}

=method ensure_board_id

Stamps the board's identity ref when it is missing and returns the id,
existing or new. It never re-keys a board: changing the id under a live board
would make every other clone read it as a foreign one (#95). Called by
C<karr init> and the import path below, the two board-birth paths; boards
from before identities existed are stamped by the first pull that finds no id
on either side.

    $store->ensure_board_id;

=cut

# The grep is not redundant with the /data-only match in list_task_refs: a ref
# that exists but holds no parseable card still loads as undef, and every
# consumer of this list calls methods on each element. One undef in here took
# out list, board, materialize and pick at once (#45), so the board list is
# filtered at the single point that produces it rather than at each of them.
sub load_tasks {
    my ($self) = @_;
    my @ids = $self->git->list_task_refs;
    return grep { defined } map { $self->git->load_task_ref($_) } @ids;
}

=method load_tasks

Returns every task on the board as a list of L<App::karr::Task> objects, in
ascending id order (L<App::karr::Git/list_task_refs> sorts numerically). Any
ref that resolves to no C<data> blob -- see L</find_task> -- is silently
skipped rather than returned as C<undef>; a single undef in this list once
took out C<list>, C<board>, C<materialize> and C<pick> at once, since every
consumer calls methods on each element (ticket #45). A ref whose C<data> blob
is present but fails to parse still dies, propagating out of this call.

    my @tasks = $store->load_tasks;

=cut

sub find_task {
    my ( $self, $id ) = @_;
    return $self->git->load_task_ref($id);
}

=method find_task

Returns the L<App::karr::Task> for C<$id>, or C<undef> when its ref does not
exist or resolves to no C<data> blob at all -- the same tolerant case
L</load_tasks> filters out of a whole-board read. A ref that does exist and
does carry a C<data> blob but fails to parse as a task still dies, the same
as L<App::karr::Task/from_string> would.

    my $task = $store->find_task(7) or die "No such task\n";

=cut

sub find_task_with_oid {
    my ( $self, $id ) = @_;
    return $self->git->load_task_ref_with_oid($id);
}

=method find_task_with_oid

Returns C<< ($oid, $task) >> for one task: the card, plus the OID of the commit
it was read from. Pair it with L</save_task_cas> to write the card back only if
nobody else has touched it in between.

    my ( $oid, $task ) = $store->find_task_with_oid(7);

=cut

sub save_task {
    my ( $self, $task ) = @_;
    # Bump `updated` centrally on every mutation of an existing task, so
    # move/edit/pick/handoff/archive get a fresh timestamp for free. A brand
    # new task keeps its own `updated` (== created); the restore/import path in
    # serialize_from bypasses this via git->save_task_ref_cas to preserve stamps.
    my $ref = "refs/karr/tasks/" . $task->id . "/data";
    $task->updated( gmtime->datetime . 'Z' ) if $self->git->ref_exists($ref);
    return $self->git->save_task_ref($task);
}

=method save_task

Writes C<$task> to its ref (C<refs/karr/tasks/ID/data>), unconditionally --
no compare-and-swap, so a concurrent writer's change can be lost under it;
see L</save_task_cas> when that matters. Bumps C<updated> to now first, but
only when the ref already exists: a brand new task keeps the C<updated>
value it was constructed with (which for a fresh L<App::karr::Task> equals
C<created>). The restore/import path bypasses this bump entirely by calling
L<App::karr::Git/save_task_ref_cas> directly, to preserve original timestamps --
see L</serialize_from>.

    $store->save_task($task);

=cut

sub create_task {
    my ( $self, $task ) = @_;
    return $self->git->save_task_ref_cas( $task, undef );
}

=method create_task

    my $ok = $store->create_task($task);

Writes a brand-new card create-only: the write lands only if no ref exists
for the card's id. Returns true when it did, and false when the id is taken --
the caller allocates another id and tries again, never the same one. This is
what keeps C<karr create> from writing over a card when the id it was handed
turns out to be in use. C<updated> is left as the card carries it.

=cut

sub save_task_cas {
    my ( $self, $task, $expected_oid ) = @_;
    # The card came from find_task_with_oid, so the ref exists by construction
    # and the `updated` bump is unconditional (see save_task above).
    $task->updated( gmtime->datetime . 'Z' );
    return $self->git->save_task_ref_cas( $task, $expected_oid );
}

=method save_task_cas

Writes a card back only if its ref still points at C<$expected_oid>, the OID
L</find_task_with_oid> read it from. Returns true when the write landed and
false when another agent changed the card first -- at which point the caller
must re-read and decide again, never retry with the value that already lost.

This is what makes C<karr pick> exclusive. The lock ref serialises agents but
cannot bind them: its holder identity is the clone's C<user.email>, which every
agent on one machine shares, so twelve parallel picks were all told they owned
the lock and all wrote their claim over each other's (#86). The compare-and-swap
is on the card itself and does not care who thinks it holds what.

    my ( $oid, $task ) = $store->find_task_with_oid(7);
    $task->claimed_by('agent-fox');
    $store->save_task_cas( $task, $oid ) or ...;  # someone else got there first

=cut

sub delete_task {
    my ( $self, $id ) = @_;
    return $self->git->delete_ref("refs/karr/tasks/$id/data");
}

=method delete_task

Deletes the ref for task C<$id> (C<refs/karr/tasks/ID/data>). Returns C<1>
when this call removed it and C<0> when there was no such task -- deleting a
card that is not there is not an error. A removal that is attempted and
refused C<die>s rather than returning C<0>, so a false answer here always
means "no such card", never "it may still be on the board" (see
L<App::karr::Git/delete_ref>).

    $store->delete_task(7);

=cut

sub list_karr_refs {
    my ($self) = @_;
    return $self->git->list_refs('refs/karr/');
}

=method list_karr_refs

Returns every ref name under C<refs/karr/>, board and metadata refs alike --
the same broad question L</has_board_refs> asks with just a boolean answer.

    my @refs = $store->list_karr_refs;

=cut

sub delete_all_karr_refs {
    my ($self) = @_;
    return $self->git->delete_refs('refs/karr/');
}

=method delete_all_karr_refs

Deletes every ref under C<refs/karr/> -- the whole board, metadata included.
Used only by C<karr destroy>; there is no per-piece variant, because a board
is what is being removed, not a task.

    $store->delete_all_karr_refs;

=cut

sub materialize_to {
    my ( $self, $board_dir, %args ) = @_;
    $board_dir = path($board_dir);
    my $tasks_dir   = $board_dir->child('tasks');
    my $config_file = $board_dir->child('config.yml');

    for my $dir ( $board_dir, $tasks_dir ) {
        die "Refusing to materialize: $dir exists and is not a directory.\n"
            if $dir->exists && !$dir->is_dir;
    }

    my @stale = $self->_materialized_cards($tasks_dir);
    my @tasks = $self->load_tasks;

    # Every path written or removed below. The targets are asked for one by
    # one too: a filesystem that ignores case holds 001-a.md as 001-a.MD,
    # which the scan for old cards does not list.
    my %stale   = map { $_ => 1 } @stale;
    my @targets = grep { !$stale{$_} }
        map { $tasks_dir->child( $_->filename ) } @tasks;

    for my $file ( $config_file, @stale, @targets ) {
        die "Refusing to materialize: $file is a directory.\n"
            if -d "$file" && !-l "$file";
    }

    # Ticket #48: what is already there is not karr's to replace, tracked by
    # git or not. Refuse before anything is written -- not even the
    # directories are created on this path. -l: a dangling symlink is someone's
    # file too.
    unless ( $args{force} ) {
        my @present = (
            ( grep { $_->exists || -l "$_" } $config_file ),
            @stale,
            ( grep { $_->exists || -l "$_" } @targets ),
        );
        my $arg = "$board_dir" =~ /\A-/ ? "./$board_dir" : "$board_dir";
        die "Refusing to materialize into $board_dir, which already holds:\n"
            . join( '', map { '  ' . $_->relative($board_dir) . "\n" } @present )
            . "Name another directory, or replace them with --force:\n"
            . command_hint( 'materialize', $arg, '--force' ) . "\n"
            if @present;
    }

    for my $dir ( $board_dir, $tasks_dir ) {
        eval { $dir->mkpath; 1 }
            or user_error( "Could not create $dir: ", clean_error($@) );
    }

    # A symlink is replaced, never written through: its target is not ours.
    for my $link ( grep { -l "$_" } $config_file, @targets ) {
        $link->remove;
    }

    {
        # kanban-md's schema types several config keys as Go bools and rejects
        # the integers Perl uses for them; JSON::PP is YAML::XS's mode name for
        # "dump JSON::PP::Boolean as a real YAML boolean" (ticket #60).
        local $YAML::XS::Boolean = 'JSON::PP';
        # Not DumpFile: it opens the file in text mode, which on MSWin32 writes
        # CRLF -- into a view whose task files are LF and that kanban-md reads
        # too (k328).
        $config_file->spew_utf8( yaml_dump(
            App::karr::Config->file_view_config(
                $self->load_config,
                next_id => $self->peek_next_id,
            ),
        ) );
    }

    $_->remove for @stale;

    for my $task ( @tasks ) {
        $task->save($tasks_dir);
    }

    return $board_dir;
}

=method materialize_to

Writes the board out to C<$board_dir> as a kanban-md file view: a F<config.yml>
plus a F<tasks/> directory of cards, creating the directory when needed.

Dies without writing anything when C<$board_dir> already holds a F<config.yml>
or a card (C<tasks/NNN-slug.md>, the way karr and kanban-md name them), naming
each one. C<< force => 1 >> replaces them and removes the old cards first. Any
other file is left alone. A symlink at a path to be written is replaced, not
followed. A directory where a file belongs, or a directory that cannot be
created, is refused with or without C<force>.

    $store->materialize_to($dir);
    $store->materialize_to( $dir, force => 1 );

=cut

# The files in tasks/ that a previous materialization could have written, i.e.
# everything shaped like App::karr::Task::filename -- which is also kanban-md's
# own task-filename prefix (`^(\d+)-` in internal/task/find.go). Anything else
# in the directory belongs to the project, not to karr, and is never swept
# (ticket #48).
sub _materialized_cards {
    my ( $self, $tasks_dir ) = @_;
    return () unless $tasks_dir->exists;
    return sort { $a->basename cmp $b->basename }
        $tasks_dir->children(qr/\A\d+-.*\.md\z/);
}

sub serialize_from {
    my ( $self, $board_dir, $took ) = @_;
    $board_dir = path($board_dir);
    $took //= {};
    $took->{$_} //= [] for qw( deleted replaced );

    # Whether this import is the board's birth or a write into one that was
    # already here. Asked before anything below writes a ref, since every write
    # would answer it "already here"; the encoding marker at the bottom hangs
    # on the difference (#132).
    my $born_here = !$self->has_board_refs;

    # Ticket #70: parse the entire view before a single ref is touched, so one
    # malformed card leaves the board exactly as it was instead of half
    # imported with the prune never reached. Reading the config here rather
    # than writing it keeps that promise for the config too.
    my $tasks_dir = $board_dir->child('tasks');
    my @files     = $tasks_dir->exists
        ? sort { $a->basename cmp $b->basename } $tasks_dir->children(qr/\.md$/)
        : ();

    my ( @tasks, %rejected, %files_by_id );
    for my $file (@files) {
        # Keep YAML booleans distinct from numeric IDs during import preflight.
        my $task = eval {
            local $YAML::XS::Boolean = 'JSON::PP';
            App::karr::Task->from_file($file);
        };
        unless ($task) {
            $rejected{"$file"} = $@ || "unknown error\n";
            next;
        }
        my $id = $task->id;
        unless ( defined $id && !ref $id && $id =~ /\A[1-9][0-9]*\z/ ) {
            $rejected{"$file"} = "Task id must be a canonical positive decimal integer ($file)\n";
            next;
        }
        push @{ $files_by_id{$id} }, $file;
        push @tasks, $task;
    }
    for my $id ( sort keys %files_by_id ) {
        my $files = $files_by_id{$id};
        next unless @$files > 1;
        for my $file (@$files) {
            $rejected{"$file"} = "Duplicate task id $id ($file)\n";
        }
    }
    my @rejected = map { $rejected{"$_"} } grep { exists $rejected{"$_"} } @files;
    # kanban-md skips malformed files and carries on, but import cannot: a
    # skipped card's ref would be pruned below, turning an unreadable file into
    # a deleted task. All or nothing -- and every rejected file is named, which
    # a bare "Invalid task format" never was.
    if (@rejected) {
        die "Refusing to import from $board_dir: "
            . scalar(@rejected)
            . " of " . scalar(@files) . " task file(s) could not be parsed:\n"
            . join( '', map { my $why = $_; chomp $why; "  $why\n" } @rejected )
            . "No refs were changed. Fix or remove those files and import again.\n";
    }

    my $config_file = $board_dir->child('config.yml');
    my $config = $config_file->exists
        ? ( LoadFile( $config_file->stringify ) // {} )
        : undef;
    # A config.yml that is not a mapping is a broken view, and the import path
    # names what is wrong with a view rather than dying inside a dereference --
    # the same promise it already makes for a malformed card above. Reaching
    # the delete below with a list here died with a bare "Not a HASH reference"
    # and a line number.
    die "Refusing to import from $board_dir: "
        . "its config.yml is not a mapping.\nNo refs were changed.\n"
        if defined $config && ref $config ne 'HASH';

    my $view_next_id;
    if ( defined $config ) {
        # next_id belongs to refs/karr/meta/next-id, not to the config; the
        # seeding below owns it. materialize writes it into the view purely
        # because kanban-md refuses a config without it (ticket #60) -- but the
        # value still carries information, so keep it for the floor below.
        my $raw = delete $config->{next_id};
        $view_next_id = $raw
            if defined $raw && !ref $raw && $raw =~ /\A\d+\z/ && $raw >= 1;
    }

    # Nothing above this line wrote anything.
    if ( defined $config ) {
        # Reconcile against what refs/karr/config already says instead of
        # replacing it (tickets #87, #88). The file view is a lossy projection:
        # kanban-md rewrites config.yml as soon as it loads one and drops every
        # key its Go schema does not know, so a replace silently un-did
        # `karr disable` and recorded kanban-md's migrated defaults as
        # deliberate per-board overrides.
        my $reconciled = App::karr::Config->reconcile_view_config(
            $self->load_config_overrides, $config );
        # A config the ref already holds is left as it is: no second commit
        # that says the same (k499).
        $self->save_config($reconciled) unless $self->_holds_config($reconciled);
    }
    elsif ( !$self->board_exists ) {
        # Import is a bootstrap path (#30), so it has to leave a board karr
        # will actually write to. A kanban-md tasks/ view with no config.yml
        # otherwise produced tasks and a counter but no refs/karr/config --
        # exactly the half-board every write command now refuses (#62), which
        # made `karr create` right after a successful import impossible.
        $self->save_config( App::karr::Config->default_config );
    }

    # What this import took off the board, for the caller to say and to log
    # (k419): the pull in front of an import turns "replace my view" into
    # "replace what other clones published since", and a card count says
    # nothing about which cards that was.
    #
    # Filled as it happens, into the caller's own hash when one is handed in:
    # an import that dies further down has still taken these, and the caller
    # is the one who can say so (k499).
    my ( $replaced, $deleted ) = @$took{qw( replaced deleted )};
    my %seen;
    # In the order of their ids, so that both lists are in ascending order at
    # every moment and not only at the end.
    for my $task ( sort { $a->id <=> $b->id } @tasks ) {
        push @$replaced, $task->id + 0 if $self->_write_view_card($task);
        $seen{ $task->id } = 1;
    }

    for my $id ( $self->git->list_task_refs ) {
        next if $seen{$id};
        push @$deleted, $id + 0 if $self->delete_task($id);
    }

    # Bootstrap fix (#30): import does not require a pre-existing board, so on a
    # fresh repo meta/next-id is missing and a following `karr create` would
    # re-allocate an already-imported id. Seed next-id past the highest imported
    # id when the stored next-id is missing or stale, but never lower a next-id
    # that is already ahead of the view (an existing healthy board is untouched).
    #
    # The view's own next_id is part of that floor (ticket #90). Seeding from
    # the highest card alone retired ids the other side of the bridge had
    # already burned: a kanban-md board whose next_id ran ahead of its highest
    # card -- which is every board that ever lost one -- handed the next
    # `karr create` an id kanban-md considers used. Forward only, in both
    # directions, which is kanban-md's own rule for this value
    # (internal/task/consistency.go, syncNextID: max(stored, highest id + 1)).
    my $floor = 1;
    if (%seen) {
        my ($max_id) = sort { $b <=> $a } keys %seen;
        $floor = $max_id + 1;
    }
    $floor = $view_next_id if defined $view_next_id && $view_next_id > $floor;
    $self->set_next_id($floor) if $self->peek_next_id < $floor;

    # Everything just written came from character-level file reads (LoadFile,
    # Task->from_file) and so satisfies the current encoding contract -- but the
    # marker speaks for the whole board, not for the refs this import happened
    # to rewrite. On a board that was already here, import replaces the task
    # refs and leaves the activity log under refs/karr/log/ alone (and the
    # config too, when the view carries no config.yml), so a pre-0.403 board
    # keeps double-encoded payloads that the marker would then declare clean:
    # every old log entry read as mojibake and `karr repair` reported the board
    # as up to date (#132, the same defect as `karr init` on a half-board).
    # Only a board born in this import gets the claim; on any other, the
    # read-path repair keeps running and `karr repair --yes` stays the one
    # command that may stamp, because it is the one that rewrites every ref.
    $self->stamp_encoding_version if $born_here;

    # Import is a board-birth path like init (#30), so it stamps the board
    # identity too (#95) rather than waiting for the first pull to notice the
    # board has none. Read-before-write inside, same as the encoding marker
    # above: an existing board keeps the id it has.
    $self->ensure_board_id;

    return $took;
}

# One card of the view onto its ref, verbatim -- the restore/import path keeps
# the original `updated` stamp, also when it writes over a card that is there
# -- and whether that replaced a card that read differently. A ref that holds
# the same card already is not written (k499).
#
# Read and written under one compare-and-swap, so that the answer is about the
# card this write replaced and not about one read a moment earlier.
sub _write_view_card {
    my ( $self, $task ) = @_;
    my $git = $self->git;
    my $id  = $task->id;
    my $ref = 'refs/karr/tasks/' . $id . '/data';
    return $git->retry_contended( 'ref ' . $ref, sub {
        my ( $oid, $was ) = $git->read_ref_with_oid($ref);
        # A ref with nothing in it is no card to any reader (find_task).
        my $held = defined $oid && length $was ? 1 : 0;
        # The same card is left as it is, whatever bytes it is written in:
        # nothing to replace, and no stamp only the view carries to store.
        return 0 if $held && !$self->_card_differs( $id, $was, $task );
        return () unless $git->save_task_ref_cas( $task, $oid );
        return $held;
    } );
}

# Whether the document a task ref held ($was, as read_ref hands it out) is
# another card than the card of the view ($task) written over it. The same
# bytes are the same card. Otherwise both are compared the way karr writes a
# card: a ref written by another tool, by hand or double-encoded by karr 0.402
# or earlier holds other bytes than its own round trip through materialize and
# import, and is the same card. A ref that is no card at all has been replaced
# by one.
#
# A `created` or `updated` the stored document does not carry is left out of
# that (k509). The card gets the time of the load for it -- here, and a moment
# earlier in the materialize that wrote the view -- so every card of another
# tool was named as replaced by its own round trip. It says nothing about the
# card, and the view's value stands in for it. Only on this side: a view
# without a stamp the stored card carries puts the time of the import where
# that stamp stood, and that is another card.
#
# The id is the ref's on both sides wherever the stored frontmatter names the
# id of its ref, and is written in quotes or without depending on whether it
# was read as text and on whether anything has used it as a number since:
# `id: "3"` came out of materialize as `id: 3` and was named as replaced by
# that. The view's id stands in for it too. A frontmatter that names another id
# or none (k464, k465) keeps what it says, and differs from the view's.
sub _card_differs {
    my ( $self, $id, $was, $task ) = @_;
    my $new = $task->to_markdown;
    chomp( my $written = $new );
    return 0 if $was eq $written;
    my ($card) = $self->git->task_or_unreadable( $id, $was );
    return 1 unless $card;
    my %of_the_view = map { $_ => $task->$_ } ref($card)->stamped_by_load($was);
    $of_the_view{id} = $task->id unless $card->has_frontmatter_id;
    return $card->copy_with(%of_the_view)->to_markdown eq $new ? 0 : 1;
}

=method serialize_from

Reads a file view at C<$board_dir> back into C<refs/karr/*>: a card the view
holds is written to its task ref unless the ref already holds that card, refs
the view does not mention are pruned, and the id counter is moved up to
whichever is higher, the highest imported id plus one or the view's own
C<next_id>. It is never moved down -- an id another tool has already handed
out must not be handed out again (ticket #90).

The config is reconciled rather than replaced. Tasks are the whole truth of the
file view; its F<config.yml> is not, because anything that loads the view may
rewrite it into a schema of its own. So the view speaks only for the keys it
carries and karr models, and C<refs/karr/config> keeps the rest -- see
L<App::karr::Config/reconcile_view_config>. A reconciled config that
C<refs/karr/config> already holds is not written again.

What is the same is left as it is: importing the view L</materialize_to> just
wrote changes no ref.

Every card is parsed and the config is checked before the first ref is written,
so a malformed file or a config that is no board config aborts the whole import
-- listing each rejected file and its reason -- with the board left exactly as
it was (ticket #70). Refusing an empty view is the caller's job; see
L<App::karr::Cmd::Import>. The writes after that are no transaction: one that
fails -- a ref that cannot be written or removed -- stops the import with the
refs before it changed. See C<$took> below for what the caller is left with.

Importing into a repository that held nothing under C<refs/karr/> also creates
the board: it writes a config when the view has none, seeds the counter, stamps
the board identity, and stamps the encoding marker. Importing into a board that
was already there does B<not> stamp the marker -- see
L</stamp_encoding_version>.

Returns what the import took off the board, as a hash reference of two lists
of task ids, each in ascending order:

    { deleted => [ 2, 5 ], replaced => [ 1 ] }

C<deleted> are the cards whose refs it removed because the view does not hold
them. C<replaced> are the cards it wrote over a card that read differently:
the document the ref held and the document written are compared as bytes and,
where those differ, as karr writes each of them, so a ref that another tool
wrote, or that holds the double-encoded frontmatter of karr 0.402 or earlier,
is not replaced by its own round trip through the view. A C<created> or
C<updated> the stored document does not carry is left out of the comparison:
such a card gets the time of each load for it
(L<App::karr::Task/stamped_by_load>), L</materialize_to> writes that time into
the view, and whatever the view says there is no difference. The other way
round it is one: a view without a stamp the stored card carries puts the time
of the import in its place. An C<id> is the same id with quotes around it and
without, as long as the stored frontmatter names the id of its ref; one that
names another id or none (L<App::karr::Task/frontmatter_id>) differs from the
view's. A card that is the same by this comparison is not written: its ref
keeps the document and the commit it had, so a card of another tool keeps its
own bytes and gets none of the stamps the view carries for it. A ref that held
no readable card counts as replaced. A card the board did not hold is written
and is in neither list, and so is one left as it was. Each card is read and
written under one compare-and-swap, so the answer is about the card that write
replaced. Nothing is logged here: the activity log is the caller's.

    my $took = $store->serialize_from( $view_dir );

A hash reference handed in as the second argument is the one filled and
returned. Both lists are there from the start and grow as each ref is removed
or written over, so a caller that catches the exception of an import that
stopped half way reads from it what was taken until then:

    my %took;
    eval { $store->serialize_from( $view_dir, \%took ); 1 }
        or warn "stopped after deleting @{ $took{deleted} }\n";

=cut

sub snapshot {
    my ($self) = @_;
    my %snapshot;
    for my $ref ( $self->list_karr_refs ) {
        $snapshot{$ref} = $self->git->read_ref($ref);
    }
    return {
        version => 1,
        refs => \%snapshot,
    };
}

=method snapshot

Reads every ref under C<refs/karr/> into a plain hash reference:
C<< { version => 1, refs => { $ref_name => $content, ... } } >>, where
C<$content> is that ref's raw stored text (config YAML, a task's Markdown
document, or a bare id/hex string for the meta refs) via
L<App::karr::Git/read_ref>. C<karr backup> writes this straight to YAML; pair
with L</restore_snapshot> to write one back onto C<refs/karr/*>.

    my $snapshot = $store->snapshot;

=cut

sub restore_snapshot {
    my ( $self, $snapshot ) = @_;
    my $refs = $snapshot->{refs} || {};
    # A snapshot taken before board identities existed carries no board-id
    # ref, and replace_board_refs makes the board exactly the snapshot -- so
    # installing one verbatim would strip this board's identity, and the push
    # that follows would prune it off the remote too, disarming the
    # swapped-remote guard (#95) on every clone. Keep the standing id across
    # such a content restore. A snapshot that does carry an id -- the board's
    # own, or a foreign board's in a deliberate takeover -- is installed as is.
    my $standing = $self->git->read_board_id_ref;
    my $ok = $self->git->replace_board_refs($refs);
    $self->git->write_board_id_ref($standing)
        if defined $standing && !exists $refs->{'refs/karr/meta/board-id'};
    return $ok;
}

=method restore_snapshot

Makes the board consist of exactly the refs in the snapshot. Every ref name is
checked and every commit object built before the first ref moves, so a snapshot
karr cannot write is refused with the board untouched instead of destroying it
on the way through (#47). See L<App::karr::Git/replace_board_refs>.

    $store->restore_snapshot( $snapshot );

=cut

# What refs/karr/config stores for a config: the sparse overrides plus the
# schema version.
sub _config_overrides {
    my ($effective) = @_;
    my $overrides = _diff_hashes( App::karr::Config->default_config, $effective );
    $overrides->{version} = $effective->{version} // 1;
    return $overrides;
}

sub _diff_hashes {
    my ( $defaults, $effective ) = @_;
    my %diff;
    for my $key ( keys %{ $effective // {} } ) {
        next if $key eq 'next_id';
        my $have_default = exists $defaults->{$key};
        my $default = $defaults->{$key};
        my $value   = $effective->{$key};

        if ( ref($value) eq 'HASH' && ref($default) eq 'HASH' ) {
            my $nested = _diff_hashes( $default, $value );
            $diff{$key} = $nested if keys %$nested;
        } elsif ( !$have_default || !_same_value( $default, $value ) ) {
            $diff{$key} = $value;
        }
    }
    return \%diff;
}

sub _same_value {
    my ( $left, $right ) = @_;
    return 0 if ref($left) ne ref($right);
    if ( ref($left) eq 'HASH' ) {
        return 0 unless keys(%$left) == keys(%$right);
        for my $key ( keys %$left ) {
            return 0 unless exists $right->{$key};
            return 0 unless _same_value( $left->{$key}, $right->{$key} );
        }
        return 1;
    }
    if ( ref($left) eq 'ARRAY' ) {
        return 0 unless @$left == @$right;
        for my $i ( 0 .. $#$left ) {
            return 0 unless _same_value( $left->[$i], $right->[$i] );
        }
        return 1;
    }
    return ( defined $left ? $left : '' ) eq ( defined $right ? $right : '' );
}

1;
