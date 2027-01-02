# ABSTRACT: karr-foundation per-repo state -- lock file, JSON state, cooldown backoff

package App::karr::Foundation::State;
our $VERSION = '0.701';
use Moo;
use Path::Tiny;
use Fcntl qw( LOCK_EX LOCK_NB LOCK_UN );
use App::karr::Encoding qw( json_encode json_decode );
use Scalar::Util qw( blessed );
use Try::Tiny;

=head1 DESCRIPTION

L<App::karr::Foundation::State> owns the gitignored per-repo sidecar files
that L<App::karr::Foundation> keeps outside the board: the advisory
C<.karr.lock>, the JSON C<.karr.state> (board hash, per-task attempt counters,
cooldown), and the exponential cooldown backoff applied after a common-error
run. It holds a weak back-reference to the owning foundation for shared
options (C<dry_run>) and helpers (C<_say_verbose>).

A state file that does not decode as a JSON object counts as empty, is named
once on STDERR and is replaced by the next write. One that is there and cannot
be read is never written over. A lock file that cannot be written is reported
as a problem rather than as held; one that cannot be removed on release is
warned about, and the lock is released all the same.

Whether the state can be written is found out by writing it, under the lock
and before an agent is started: the file is written back byte for byte, and
where there is none an empty one is written and removed again. A state that
cannot be written is reported as a problem of the board, in the shape of the
one that cannot be read.

=cut

=attr foundation

The owning L<App::karr::Foundation> instance, held C<weak_ref> to avoid a
reference cycle. Supplies C<dry_run> (every writing method here is a no-op
under it) and C<_say_verbose>, and holds the open lock filehandles this
class's lock methods stash and recover between acquire and release.

=cut

has foundation => (
  is       => 'ro',
  weak_ref => 1,
  required => 1,
);

# ---------------------------------------------------------------------------
# Lock file — flock-gated, holds the work, not the watcher
# ---------------------------------------------------------------------------
#
# The lock names the work, not the foundation process: a stale foundation (a
# SIGTERM-restart, a segfault, a hung shell waiting for a child that has been
# reaped by init) used to leave a .karr.lock naming a pid nobody could ever
# own again, while the lock file was the only thing keeping the next tick from
# starting a second agent (#162, #163). The gate is now flock(2): the
# foundation that holds the exclusive lock on the file holds the board, and
# the recorded pid/pgid are evidence (for `karr-foundation --status` and the
# SIGTERM handler) rather than authority.
#
# File contents are JSON: { pid, pgid, agent_pid, started }. flock on an open
# fd is the source of truth: the Foundation instance keeps an open fd for the
# lifetime of the lock and only closes it on release. A stale .karr.lock — one
# nobody flocks — is not held even if the recorded pid is alive in some other
# context, and a process whose recorded pid matches $$ but which never flock'd
# the file has no claim.
#
# Two ticks that overlap, the normal case while a max_runtime-sized drain is
# still running and cron fires again, now race on flock: exactly one wins,
# exactly one is told to skip (#162). The "tight while-loop" the POD used to
# recommend no longer relies on the lock file as a polite signal — under the
# new semantics two consecutive tight loops cannot both pass _lock_held,
# because the second one will lose the flock race. That is intentional and
# desired.

sub _lock_file { path( $_[1]->child('.karr.lock') ) }

# Read the lock metadata — pid/pgid/agent_pid/started — without taking the
# flock. Used by the SIGTERM handler in Foundation.pm and by --status, which
# have to look at the file without acquiring it. Unreadable files (missing,
# corrupt) yield undef rather than dying — the caller can fall back to "no
# live agent" if it wants.
#
# We do NOT use Path::Tiny's slurp here: slurp opens a second fd and calls
# flock() LOCK_EX on it (blocking). When this foundation still holds the
# lock through its own fd, the second fd's flock blocks forever — the
# documented quirk is that flock per-open-file-description can deadlock
# when one process owns the only exclusive lock. Use raw sysread instead;
# the flock doesn't block our own reads, only other flocks.
sub _read_lock_metadata {
  my ( $self, $repo ) = @_;
  my $lock = $self->_lock_file( $repo );
  return undef unless $lock->exists;
  open( my $fh, '<', "$lock" ) or return undef;
  my $raw = '';
  my $buf = '';
  while (1) {
    my $n = sysread( $fh, $buf, 4096 );
    last unless defined $n && $n;
    $raw .= $buf;
    last if $n < 4096;
  }
  close $fh;
  return undef unless length $raw;
  my $data = try { json_decode($raw) } catch { return undef };
  return ref $data eq 'HASH' ? $data : undef;
}

# Held iff someone holds the flock. We probe with LOCK_EX LOCK_NB: on success
# the lock is stale (no holder), we release and report 0; on EWOULDBLOCK
# someone else owns it and we report 1. A file we can read but not flock is
# held; a file we can read and flock is not. Missing files are not held.
sub _lock_held {
  my ( $self, $repo ) = @_;
  my $lock = $self->_lock_file( $repo );
  return 0 unless $lock->exists;
  open( my $fh, '<', "$lock" ) or do {
    # Unlinked by another tick that just released; the next acquire will
    # recreate it. Treat as not held.
    return 0;
  };
  if ( flock( $fh, LOCK_EX | LOCK_NB ) ) {
    flock( $fh, LOCK_UN );
    close $fh;
    return 0;
  }
  close $fh;
  return 1;
}

# Try to take the lock. Returns 1 on success, 0 on EWOULDBLOCK (someone else
# holds it). On success the Foundation instance keeps an open fd to the file
# in $self->foundation->{_lock_fhs}{$repo}; the fd holds the flock until
# _release_lock closes it. Without that open fd the flock would evaporate on
# close — flock is per-process-per-fd, not per-path.
#
# A file that cannot be opened for writing -- a board directory this process
# may not write, a file of that name it may not -- is a 0 as well, and nobody
# holds it: waiting does not end it. `problem => \$line` gets one line naming
# the file and the system's reason, in the shape of a .karr problem
# (App::karr::Foundation/_load_karr); the caller names the board and skips it
# (k519).
#
# A flock is on the file, not on its name, and a release takes the name away
# (_remove_held_lock). A tick that opened the file before a release and got
# the flock after it holds a file no later tick can find: the next one creates
# a fresh .karr.lock and locks that, two agents on one board (k441). So the
# flock only counts when the path still names the file it is on; otherwise let
# go and try again on the file that is there now. A handful of rounds -- each
# one lost means another tick took and released the board in the meantime --
# then the answer is the one for a board that is locked.
sub _acquire_lock {
  my ( $self, $repo, %meta ) = @_;
  return 1 if $self->foundation->dry_run;
  my $lock = $self->_lock_file( $repo );
  my $fh;
  for ( 1 .. 5 ) {
    my $try;
    unless ( open( $try, '>>', "$lock" ) ) {
      ${ $meta{problem} } = "$lock cannot be written: $!" if $meta{problem};
      return 0;
    }
    unless ( flock( $try, LOCK_EX | LOCK_NB ) ) {
      close $try;
      return 0;
    }
    if ( $self->_lock_fh_at_path( $try, $lock ) ) {
      $fh = $try;
      last;
    }
    close $try;
  }
  return 0 unless $fh;
  # We hold the exclusive lock. Truncate so a stale write from a previous
  # holder doesn't survive the upgrade — flock is process-scoped to us now,
  # but truncate ensures our write below is the only content.
  truncate $fh, 0;
  seek $fh, 0, 0;
  my $pid = $meta{pid} // $$;
  my $data = {
    pid       => $pid,
    pgid      => $meta{pgid},
    agent_pid => $meta{agent_pid},
    started   => $meta{started} // time,
  };
  $fh->autoflush(1);
  $fh->print( json_encode($data) );
  # Stash the open fd so the flock outlives this method. Closing the original
  # would drop the flock immediately and the next probe would find the lock
  # free. Foundation's instance attribute owns the fds until _release_lock.
  $self->foundation->_keep_lock_fh( $repo, $fh );
  return 1;
}

# Does the path still name the file this handle is on? Device and inode of
# both. A path that names nothing, or another file, is a no.
#
# MSWin32 always answers yes: fstat on a handle and stat on a path do not
# report comparable device and inode numbers on every perl there (inode 0 on
# an old one, k386), and a no would refuse every acquire. Its release keeps
# the order it always had (_remove_held_lock), and it runs no drain (k328).
sub _lock_fh_at_path {
  my ( $self, $fh, $lock ) = @_;
  return 1 if $^O eq 'MSWin32';
  my @held = stat $fh     or return 0;
  my @path = stat "$lock" or return 0;
  return $held[0] == $path[0] && $held[1] == $path[1] ? 1 : 0;
}

# The end of a release, ordinary or forced: remove the file, then drop the
# flock by closing the handle -- in that order. Closed first, the file would
# be anybody's to flock while it still has its name, and the tick that took it
# then would hold a file this release is about to remove (k441). Removed under
# the flock, a tick either is refused (it asked before the close) or finds out
# in _acquire_lock that its file has no name any more (it asked after).
#
# What is removed is the file this handle is on, and only while the path still
# names it: a name taken from under us (an rm by hand) and given to a file
# another tick locked is that tick's. The recorded pid is the second check it
# always was -- a file that names another process is left alone.
#
# The pid is read through _read_lock_metadata, a plain sysread on a handle of
# its own that takes no flock. Path::Tiny's slurp would take one, and wait for
# ever on the flock this process still holds.
#
# MSWin32 cannot remove a file that is open, nor read one another handle has
# locked: there the handle is closed first and the file removed after, as it
# always was.
#
# A file that cannot be removed -- the board directory is not this process's
# to write -- stays, and the release goes on to drop the flock: the flock is
# the lock, and a file nobody flocks is nobody's. It is said on STDERR and
# thrown at nobody; a release that threw took the tick of every other board
# with it (k519).
sub _remove_held_lock {
  my ( $self, $repo, $fh ) = @_;
  my $lock = $self->_lock_file( $repo );
  close $fh if $^O eq 'MSWin32';
  my $meta = $self->_read_lock_metadata( $repo );
  if ( ( !$meta || !defined $meta->{pid} || $meta->{pid} == $$ )
    && $self->_lock_fh_at_path( $fh, $lock ) ) {
    try {
      $lock->remove if $lock->exists;
    } catch {
      my $why = blessed($_) && $_->isa('Path::Tiny::Error')
        ? $_->{err} : "$_";
      $why =~ s/\s+\z//;
      warn "karr-foundation: cannot remove $lock: $why "
         . "-- the lock is released, the file stays\n";
    };
  }
  # else: the file at the path is not ours to remove -- it names another
  # process, or it is not the file we locked. Leave it; whoever holds it
  # releases it, and a file nobody flocks is nobody's lock.
  close $fh unless $^O eq 'MSWin32';
  return;
}

# Release iff we still own it. The Foundation holds the lock fd in its
# instance state; we recover it and hand it to _remove_held_lock, which
# removes the file and then closes the fd (closing drops the flock — flock is
# per open file description). We do NOT re-flock the same file from a second
# fd: on Linux flock locks are per open file description, not per process, so
# a second fd from the same process attempting LOCK_EX|LOCK_NB against the
# first fd's LOCK_EX fails with EWOULDBLOCK and we would skip the unlink —
# locking ourselves out forever. The fd is the proof we held the lock.
sub _release_lock {
  my ( $self, $repo ) = @_;
  return if $self->foundation->dry_run;
  my $fh = $self->foundation->_take_lock_fh( $repo );
  return unless $fh;
  $self->_remove_held_lock( $repo, $fh );
  return;
}

# Force-release for the SIGTERM handler: we are on the way out and cannot
# trust the normal release path to run. Same rule — the open fd is proof,
# the recorded pid is the second check — and like the normal release it
# writes nothing to .karr.log.
sub _force_release_lock {
  my ( $self, $repo ) = @_;
  return if $self->foundation->dry_run;
  my $fh = $self->foundation->_take_lock_fh( $repo );
  return unless $fh;
  $self->_remove_held_lock( $repo, $fh );
  return;
}

# ---------------------------------------------------------------------------
# State file
# ---------------------------------------------------------------------------

sub _state_file { path( $_[1]->child('.karr.state') ) }

# The state files already reported as unreadable, by path.
has _unreadable_named => (
  is      => 'ro',
  default => sub { {} },
);

# What an existing state file holds, as a hash. One that does not decode or
# decodes to something else counts as empty -- the next write puts a fresh
# object in its place -- and is named once per process: a tick reads the file
# many times over (k446). The reason is a fixed one; the decoder's own text
# quotes the file (k512).
#
# One that is there and cannot be read -- no permission, an I/O error, a
# directory of that name -- is not damaged, and nothing is known of what it
# holds: undef, which no caller writes over (k513). $$unread, where asked for,
# gets the $! of the read and the caller does the naming; without it the file
# is named here, once as well.
sub _read_state {
  my ( $self, $state_file, $unread ) = @_;
  my ( $why, $error );
  my $data = try {
    # Bytes that are no UTF-8 would be quoted by the warning they cause.
    local $SIG{__WARN__} = sub { die $_[0] };
    json_decode( $state_file->slurp_utf8 );
  } catch {
    if ( blessed($_) && $_->isa('Path::Tiny::Error') ) {
      $error = $_->{err};
    }
    else {
      my ( $offset ) = "$_" =~ /at character offset (\d+)/;
      $why = 'does not decode as JSON'
        . ( defined $offset ? " (character offset $offset)" : '' );
    }
    undef;
  };
  return $data if ref $data eq 'HASH';
  my $named = $self->_unreadable_named->{"$state_file"}++;
  if ( defined $error ) {
    if ( $unread ) {
      $$unread = $error;
    }
    elsif ( !$named ) {
      warn "karr-foundation: cannot read $state_file: $error "
         . "-- left as it is\n";
    }
    return undef;
  }
  warn "karr-foundation: cannot read $state_file: "
     . ( $why // 'not a JSON object' ) . " -- treated as empty\n"
    unless $named;
  return {};
}

# One line naming a state file that is there and cannot be read, in the shape
# of a .karr problem (App::karr::Foundation/_load_karr), or undef. Whoever is
# about to start something on the board asks first and starts nothing: under a
# state nobody can read the cooldown and the attempt counters are unknown, and
# what the run has to record could not be added to it (k513).
sub _state_problem {
  my ( $self, $repo ) = @_;
  my $state_file = $self->_state_file( $repo );
  return undef unless $state_file->exists;
  my $error;
  $self->_read_state( $state_file, \$error );
  return defined $error ? "$state_file cannot be read: $error" : undef;
}

# One line naming a state file that cannot be written, in the same shape, or
# undef. Asked with the board lock held and before anything is started: a run
# whose cooldown, attempt and stall counters cannot be written down holds no
# later tick back, and its agent would be started again on every one (k527).
#
# Found out by writing, not from mode bits: the state is written by replacing
# the file, which needs the directory, and what the directory allows this
# process is known to the system alone. What is written is what is there, byte
# for byte and not through the decoder, so a state written by hand or one that
# does not decode is the same file afterwards. Where there is none yet, an
# empty one is written and taken away again: nothing is there afterwards, as
# before. The lock is what makes writing back safe -- every write of the state
# is made under it.
#
# A state that cannot be read at this point has the line of _state_problem.
# Nothing is written under --dry-run, so nothing is asked.
sub _state_write_problem {
  my ( $self, $repo ) = @_;
  return undef if $self->foundation->dry_run;
  my $state_file = $self->_state_file( $repo );
  my $had        = $state_file->exists;
  my ( $raw, $problem );
  try {
    $raw = $had ? $state_file->slurp_raw : json_encode( {} );
  } catch {
    $problem = "$state_file cannot be read: " . $self->_system_reason($_);
  };
  return $problem if defined $problem;
  try {
    $state_file->spew_raw($raw);
  } catch {
    $problem = "$state_file cannot be written: " . $self->_system_reason($_);
  };
  return $problem if defined $problem;
  # An empty state that stays is what no state is: not a reason to skip.
  try { $state_file->remove } unless $had;
  return undef;
}

# The system's own words out of what a file operation threw. Path::Tiny puts
# the $! of a temporary file it could not create at the end of a sentence that
# names that file; the $! of every other step is all it says. Either way the
# reason is what follows the last colon, and no path is in it.
sub _system_reason {
  my ( $self, $error ) = @_;
  return "an error that is not the system's"
    unless blessed($error) && $error->isa('Path::Tiny::Error');
  my ( $reason ) = $error->{err} =~ /([^:]*)\z/;
  $reason =~ s/\A\s+|\s+\z//g;
  return $reason;
}

sub _state_get {
  my ( $self, $repo, $key ) = @_;
  my $state_file = $self->_state_file( $repo );
  return undef unless $state_file->exists;
  my $data = $self->_read_state( $state_file ) or return undef;
  return $data->{$key};
}

sub _state_set {
  my ( $self, $repo, %kv ) = @_;
  return if $self->foundation->dry_run;
  my $state_file = $self->_state_file( $repo );
  my $data = $state_file->exists ? $self->_read_state( $state_file ) : {};
  return unless $data;
  $data->{$_} = $kv{$_} for keys %kv;
  $state_file->spew_utf8( json_encode( $data ) );
}

# Drop keys entirely rather than null them: .karr.state is read by an operator
# as much as by karr, and a key that is still there describes the last run. A
# last_error left behind by a run three cooldowns ago, sitting next to
# last_exit: 0, reads as a contradiction nobody can resolve (#160).
sub _state_del {
  my ( $self, $repo, @keys ) = @_;
  return if $self->foundation->dry_run;
  my $state_file = $self->_state_file( $repo );
  return unless $state_file->exists;
  my $data = $self->_read_state( $state_file ) or return;
  my $gone = 0;
  for my $key ( @keys ) {
    next unless exists $data->{$key};
    delete $data->{$key};
    $gone++;
  }
  return unless $gone;
  $state_file->spew_utf8( json_encode( $data ) );
}

# ---------------------------------------------------------------------------
# Exponential cooldown (1, 2, 4, 8, ... minutes, capped) on common-error
# ---------------------------------------------------------------------------

sub _cooldown_active {
  my ( $self, $repo ) = @_;
  my $until = $self->_state_get( $repo, 'cooldown_until' ) or return 0;
  return time < $until ? 1 : 0;
}

sub _set_cooldown {
  my ( $self, $repo, $karr ) = @_;
  return if $self->foundation->dry_run;
  my $base    = $karr->{cooldown_base} // 1;    # minutes at level 0
  my $cap     = $karr->{cooldown_max}  // 64;   # minutes ceiling
  my $level   = $self->_state_get( $repo, 'cooldown_level' ) // 0;
  my $minutes = $base * ( 2 ** $level );
  $minutes = $cap if $minutes > $cap;
  $self->_state_set( $repo,
    cooldown_level => $level + 1,
    cooldown_until => time + $minutes * 60,
  );
  $self->foundation->_say_verbose( "cooldown $repo -- ${minutes}m (level " . ( $level + 1 ) . ")" );
  return $minutes;
}

sub _clear_cooldown {
  my ( $self, $repo ) = @_;
  return if $self->foundation->dry_run;
  my $level = $self->_state_get( $repo, 'cooldown_level' ) // 0;
  return unless $level;
  $self->_state_set( $repo, cooldown_level => 0, cooldown_until => 0 );
}

# ---------------------------------------------------------------------------
# Attempt counter (per task, persisted in .karr.state)
# ---------------------------------------------------------------------------

sub _bump_attempts {
  my ( $self, $repo, $id ) = @_;
  my $a = $self->_state_get( $repo, 'attempts' ) // {};
  $a->{$id} = ( $a->{$id} // 0 ) + 1;
  $self->_state_set( $repo, attempts => $a );
  return $a->{$id};
}

sub _reset_attempts {
  my ( $self, $repo, $id ) = @_;
  my $a = $self->_state_get( $repo, 'attempts' ) // {};
  return unless exists $a->{$id};
  delete $a->{$id};
  $self->_state_set( $repo, attempts => $a );
}

1;