#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# The scenes put two handles of one process on .karr.lock and remove the file
# while one of them is open, which is the POSIX side of the release. MSWin32
# keeps its own order there (close, then remove) and runs no drain (k328).
BEGIN { plan skip_all => 'the lock file is removed under its flock on POSIX only' if $^O eq 'MSWin32' }
use lib 't/lib';
# A t/lib helper before any App::karr module (k402): the guard and the
# retry-pause override only reach code compiled after them.
use TestGit ();

# Ticket k441. .karr.lock is a flock(2) on a file that the release removes.
# The release used to close its handle first -- which drops the flock -- then
# read the recorded pid and remove the file. A tick that got the flock in
# between held a lock on a file that was about to lose its name: the tick after
# it found no file, created a fresh one and locked that. Two agents on one
# board, each with a lock.
#
# What is pinned:
#
#   release   The file is removed while the flock is still held, and only when
#             the path still names the file the handle is on. Both releases:
#             the ordinary one and the stop handler's.
#   acquire   A tick that got the flock looks whether the path still names the
#             file it locked. If not -- it had the file open before the release
#             and got the flock after it -- it lets go and tries again on the
#             file that is there now, a handful of times, then answers what it
#             answers for a board that is locked.
#   as before After a release the lock file is gone, and a file nobody flocks
#             is nobody's lock.
#
# The windows are a few statements wide, so nothing here waits for luck: the
# flock override below runs a hook inside the flock that _acquire_lock asks
# for, after its open, and the wrapper further down runs one inside a release,
# right after it read the recorded pid. Ticks are foundation objects of this
# process: flock(2) belongs to the open file description, so two opens of one
# process exclude each other as two processes do (t/186, ticket 162).

our $AT_FLOCK;      # code(): before every flock _acquire_lock asks for
our $FLOCKS = 0;    # how many of those there were
BEGIN {
  # Before App::karr::Foundation::State is compiled: a CORE::GLOBAL
  # replacement only binds ops compiled after it.
  *CORE::GLOBAL::flock = sub (*$) {
    my ( $fh, $op ) = @_;
    if ( ( ( caller(1) )[3] // '' ) eq 'App::karr::Foundation::State::_acquire_lock' ) {
      $FLOCKS++;
      $AT_FLOCK->() if $AT_FLOCK;
    }
    return CORE::flock( $fh, $op );
  };
}

use Fcntl qw( LOCK_EX LOCK_NB O_WRONLY O_CREAT O_EXCL );
use Path::Tiny qw( tempdir );
use POSIX ();

use App::karr::Foundation;

# One shot, inside a release: the release has read the recorded pid and has
# not removed the file yet.
our $AFTER_READ;
{
  no warnings 'redefine';
  my $read = \&App::karr::Foundation::State::_read_lock_metadata;
  *App::karr::Foundation::State::_read_lock_metadata = sub {
    my $meta = $read->(@_);
    if ( my $hook = $AFTER_READ ) {
      undef $AFTER_READ;
      $hook->();
    }
    return $meta;
  };
}

$ENV{HOME} = tempdir( CLEANUP => 1 )->stringify;

# Every tick here lives in this process and records its pid, so the pid does
# not tell them apart. What does is the start time a tick records: each gets
# one of its own.
my %MARK = ( B => 4410002, C => 4410003 );

my @RELEASES = (
  [ _release_lock       => 'the release' ],
  [ _force_release_lock => "the stop handler's release" ],
);

sub tick  { return App::karr::Foundation->new( _config_data => {} ) }
sub board { return tempdir( CLEANUP => 1 ) }
sub lock_of { return $_[0]->child('.karr.lock') }

# Device and inode of a handle or a path; '' for a path that names nothing.
sub file_id {
  my ( $what ) = @_;
  return '' unless defined $what;
  my @st = ref $what eq 'GLOB' ? stat $what : stat "$what";
  return @st ? $st[0] . ':' . $st[1] : '';
}

sub held_fh { return $_[0]->_lock_fhs->{ "$_[1]" } }

# B and C both asked for the board. Exactly one of them has it, and what it
# has is the file at the path.
sub one_holder {
  my ( $dir, %got ) = @_;
  is $got{B}{ok} + $got{C}{ok}, 1, 'of B and C exactly one holds the board'
    or diag 'B and C both hold a lock on this board';
  my ( $name ) = grep { $got{$_}{ok} } qw( B C );
  return unless $name;
  my $lock = lock_of($dir);
  ok -e "$lock", 'the lock file is there';
  is file_id( held_fh( $got{$name}{tick}, $dir ) ), file_id($lock),
    "$name holds the file at the path"
    or diag "$name holds a lock on a file that has no name any more";
  ok tick()->_lock_held($dir), 'a look from outside sees the board locked';
  my $meta = tick()->_read_lock_metadata($dir);
  is $meta && $meta->{started}, $MARK{$name}, "and the file names $name";
  return;
}

# ---------------------------------------------------------------------------
# A tick arrives while a release is under way
# ---------------------------------------------------------------------------

for my $r ( @RELEASES ) {
  my ( $release, $label ) = @$r;

  subtest "$label: a tick arrives after the pid was read and before the file is gone" => sub {
    my $dir = board();
    my ( $A, $B, $C ) = map { tick() } 1 .. 3;
    ok $A->_acquire_lock($dir), 'A holds the board';

    my $b;
    local $AFTER_READ = sub { $b = $B->_acquire_lock( $dir, started => $MARK{B} ) ? 1 : 0 };
    $A->$release($dir);
    ok defined $b, 'B asked for the board in the middle of A\'s release'
      or diag 'the release did not read the lock file: this scene needs another way in';
    $b //= 0;

    # The next tick, after the release.
    my $c = $C->_acquire_lock( $dir, started => $MARK{C} ) ? 1 : 0;
    one_holder( $dir, B => { ok => $b, tick => $B }, C => { ok => $c, tick => $C } );
  };
}

# ---------------------------------------------------------------------------
# A tick had the file open before the release and gets the flock after it
# ---------------------------------------------------------------------------

for my $r ( @RELEASES ) {
  my ( $release, $label ) = @$r;

  subtest "$label: a tick that opened the file before it gets the flock after it" => sub {
    my $dir = board();
    my ( $A, $B, $C ) = map { tick() } 1 .. 3;
    ok $A->_acquire_lock($dir), 'A holds the board';

    # B is in _acquire_lock, past its open and in front of its flock: A
    # releases, whole. B's handle is on the file A just removed.
    my $released = 0;
    local $AT_FLOCK = sub { $A->$release($dir) unless $released++ };
    my $b = $B->_acquire_lock( $dir, started => $MARK{B} ) ? 1 : 0;
    ok $released, 'A released between B\'s open and B\'s flock';

    my $c = $C->_acquire_lock( $dir, started => $MARK{C} ) ? 1 : 0;
    one_holder( $dir, B => { ok => $b, tick => $B }, C => { ok => $c, tick => $C } );

    # Whoever has it gives it back, and the board is as free as after any run.
    $_->_release_lock($dir) for $B, $C;
    ok !-e lock_of($dir)->stringify, 'after the holder\'s release the lock file is gone';
    ok !tick()->_lock_held($dir), 'and the board is free';
  };
}

subtest 'a lock file that is gone again every time: the tick gives up' => sub {
  my $dir  = board();
  my $lock = lock_of($dir);
  my $B    = tick();

  local $FLOCKS   = 0;
  local $AT_FLOCK = sub { unlink "$lock" };
  my $got = $B->_acquire_lock($dir);
  ok !$got, 'the answer is the one for a board that is locked'
    or diag 'the tick took a lock on a file that has no name';
  cmp_ok $FLOCKS, '>', 1,   "it tried again ($FLOCKS rounds)";
  cmp_ok $FLOCKS, '<=', 10, 'a handful of times, not for ever';
  ok !held_fh( $B, $dir ), 'it holds nothing';
  ok !-e "$lock", 'and leaves no file behind';

  undef $AT_FLOCK;
  ok tick()->_acquire_lock($dir), 'the next tick takes the board';
};

# ---------------------------------------------------------------------------
# A release removes the file it holds, and no other
# ---------------------------------------------------------------------------

for my $r ( @RELEASES ) {
  my ( $release, $label ) = @$r;

  subtest "$label leaves a file alone that is not the one it locked" => sub {
    my $dir  = board();
    my $lock = lock_of($dir);
    my $A    = tick();
    ok $A->_acquire_lock($dir), 'A holds the board';

    # The name is taken from under A (an rm by hand, a git clean -x), and the
    # next tick is between its flock and its write: the file at the path is
    # locked, and empty.
    unlink "$lock" or die "unlink $lock: $!";
    open my $other, '>>', "$lock" or die "open $lock: $!";
    CORE::flock( $other, LOCK_EX | LOCK_NB ) or die "flock $lock: $!";

    $A->$release($dir);
    is file_id($lock), file_id($other), 'the file at the path is still the other tick\'s'
      or diag 'A removed a lock file it never locked';
    ok tick()->_lock_held($dir), 'and the board is still locked';
    close $other;
  };
}

# ---------------------------------------------------------------------------
# As before
# ---------------------------------------------------------------------------

for my $r ( @RELEASES ) {
  my ( $release, $label ) = @$r;

  subtest "$label removes the lock file" => sub {
    my $dir = board();
    my $A   = tick();
    ok $A->_acquire_lock($dir), 'A holds the board';
    ok -e lock_of($dir)->stringify, 'the lock file is there while it does';
    is tick()->_read_lock_metadata($dir)->{pid}, $$, 'and can be read while it does';
    $A->$release($dir);
    ok !-e lock_of($dir)->stringify, 'the lock file is gone';
    ok !held_fh( $A, $dir ), 'A holds nothing';
    ok !tick()->_lock_held($dir), 'the board is free';
    ok tick()->_acquire_lock($dir), 'and the next tick takes it';
  };
}

subtest 'a lock file nobody flocks is nobody\'s lock' => sub {
  my $dir  = board();
  my $lock = lock_of($dir);
  # What a foundation that was killed outright leaves: a file that names it.
  $lock->spew_utf8( '{"pid":' . $$ . ',"started":1}' );
  my $left = file_id($lock);

  ok !tick()->_lock_held($dir), 'the board is not locked';
  my $A = tick();
  ok $A->_acquire_lock( $dir, started => 441 ), 'a tick takes it';
  is file_id($lock), $left, 'on the file that was there';
  is tick()->_read_lock_metadata($dir)->{started}, 441, 'which now names the tick';
  ok !tick()->_acquire_lock($dir), 'the next tick is refused';
  $A->_release_lock($dir);
  ok !-e "$lock", 'and the release removes the file';
};

# ---------------------------------------------------------------------------
# Processes, not objects
# ---------------------------------------------------------------------------

subtest 'ticks in processes of their own, taking and releasing in a tight loop' => sub {
  # No hook, no schedule: four processes take the board and give it back as
  # fast as they can, and whoever holds it puts down a marker that only one
  # can put down. This one waits for luck and can pass for the wrong reason;
  # it is here because everything above is one process.
  my $dir    = board();
  my $go     = $dir->child('go');
  my $marker = $dir->child('holder');
  my $rounds = 300;

  my @kids;
  for my $i ( 1 .. 4 ) {
    my $pid = fork;
    die "fork: $!" unless defined $pid;
    if ( $pid ) { push @kids, $pid; next }

    # A copy of the test process: whatever happens, it leaves here and never
    # runs the rest of this file.
    my $ok = eval {
      select undef, undef, undef, 0.02 until $go->exists;
      my $f = App::karr::Foundation->new( _config_data => {}, _chain_store => undef );
      my ( $took, $clash ) = ( 0, 0 );
      for ( 1 .. $rounds ) {
        next unless $f->_acquire_lock($dir);
        $took++;
        if ( sysopen my $m, "$marker", O_WRONLY | O_CREAT | O_EXCL ) {
          close $m;
          unlink "$marker";
        }
        else {
          $clash++;
        }
        $f->_release_lock($dir);
      }
      $dir->child("result.$i")->spew_utf8("$took $clash");
      1;
    };
    warn "process $i: $@" unless $ok;
    POSIX::_exit( $ok ? 0 : 1 );
  }

  $go->spew_utf8('go');
  waitpid $_, 0 for @kids;

  my ( $took, $clash ) = ( 0, 0 );
  for my $i ( 1 .. 4 ) {
    my $file = $dir->child("result.$i");
    my ( $t, $c ) = $file->exists ? split( ' ', $file->slurp_utf8 ) : ();
    ok defined $c, "process $i finished its rounds";
    $took  += $t // 0;
    $clash += $c // 0;
  }
  cmp_ok $took, '>', 0, "the board was taken $took times";
  is $clash, 0, 'and never by two at once';
  ok !-e lock_of($dir)->stringify, 'no lock file is left';
};

done_testing;
