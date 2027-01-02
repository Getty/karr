#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
# A t/lib helper before any App::karr module (k402): the guard and the
# retry-pause override only reach code compiled after them.
use TestGit qw( require_git_c );
require_git_c();

use Path::Tiny qw( path tempdir );
use YAML::XS ();

use App::karr::Foundation;
use App::karr::Foundation::State;
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;
use App::karr::Encoding qw( json_decode json_encode );

# Ticket k447: what a pass over a board records about its run -- the cooldown,
# the agent's failure, the board's fingerprint, how the run ended -- was
# written after the board lock was released. A tick that took the lock in
# between started an agent on a board whose last run had just failed, before
# the cooldown of that run was on disk.
#
# The order is pinned at the release itself, not over a time window: the
# release is wrapped, and what is on disk at that moment is what the next tick
# can go by. In the last scenes the next tick is run right there, the moment
# the lock is free.
#
# Throwaway repositories, and an agent that is `echo`. No real agent is started.

my @KEEP;   # Path::Tiny tempdirs vanish with their object; hold them

sub make_git_repo {
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  system( 'git', '-C', "$dir", 'init', '-q' ) == 0                          or die 'git init';
  system( 'git', '-C', "$dir", 'config', 'user.email', 'a@b.invalid' ) == 0 or die;
  system( 'git', '-C', "$dir", 'config', 'user.name', 'T' ) == 0            or die;
  return $dir;
}

sub read_json {
  my ( $file ) = @_;
  return {} unless $file->exists;
  my $data = json_decode( $file->slurp_utf8 );
  return ref $data eq 'HASH' ? $data : {};
}

# One board on the named agent `fake`.
#   status  => the status of its one card (todo)
#   command => what the agent command does after it has noted its run
#   state   => what .karr.state holds before the pass
#   agent   => what the agent's availability record holds before the pass
sub scene {
  my ( %arg ) = @_;
  my $repo  = make_git_repo();
  my $store = App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$repo" ) );
  $store->save_task( App::karr::Task->new(
    id     => $store->allocate_next_id,
    status => $arg{status} // 'todo',
    title  => 'tidy the parser',
  ) );

  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $runs    = $dir->child('runs.txt');
  my $command = "echo run >> '$runs'"
    . ( defined $arg{command} ? '; ' . $arg{command} : '' );
  my $cfg = $dir->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( { agents => { fake => { command => $command } } } ) );
  $repo->child('.karr')->spew_utf8("agent: fake\nmax_runtime: 60\n");

  $repo->child('.karr.state')->spew_utf8( json_encode( $arg{state} ) ) if $arg{state};
  $cfg->sibling('agents.state')->spew_utf8( json_encode( { fake => $arg{agent} } ) )
    if $arg{agent};
  return { repo => $repo, cfg => $cfg, runs => $runs };
}

sub foundation { return App::karr::Foundation->new( config => "$_[0]{cfg}" ) }

sub runs_of {
  my ( $s ) = @_;
  return 0 unless $s->{runs}->exists;
  return scalar( () = $s->{runs}->slurp_utf8 =~ /^run$/mg );
}

sub agent_of { return read_json( $_[0]{cfg}->sibling('agents.state') )->{fake} // {} }
sub board_of { return read_json( $_[0]{repo}->child('.karr.state') ) }

# One pass over the board. $at_release runs in place of the release of the
# board lock, is handed the release itself, and runs once: a pass it starts
# releases the ordinary way.
sub one_pass {
  my ( $s, $at_release ) = @_;
  my $release = \&App::karr::Foundation::State::_release_lock;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, @_ };
  no warnings 'redefine';
  local *App::karr::Foundation::State::_release_lock = sub {
    my @args = @_;
    return $release->(@args) unless $at_release && "$args[1]" eq "$s->{repo}";
    my $code = $at_release;
    undef $at_release;
    return $code->( sub { $release->(@args) } );
  };
  my $res = foundation($s)->_process_repo( $s->{repo} );
  $s->{warned} = join '', @warned;
  return $res;
}

# What a second tick could read while the lock is still held.
sub seen_at_release {
  my ( $s ) = @_;
  my %seen;
  my $res = one_pass( $s, sub {
    my ( $release ) = @_;
    %seen = (
      released => 1,
      held     => foundation($s)->_lock_held( $s->{repo} ),
      board    => board_of($s),
      agent    => agent_of($s),
    );
    return $release->();
  } );
  return ( $res, \%seen );
}

subtest 'a run that failed: its cooldown is on disk before the lock is released' => sub {
  my $s = scene( command => 'exit 3' );
  my ( $res, $seen ) = seen_at_release($s);

  is $res->{outcome}, 'common-error', 'the pass ends in a common error';
  is runs_of($s), 1, 'and the agent ran once';
  ok $seen->{released}, 'the lock was released';
  ok $seen->{held}, 'and was still held when the state was read';
  my $board = $seen->{board};
  is $board->{cooldown_level}, 1, 'the cooldown level is on disk';
  cmp_ok $board->{cooldown_until} // 0, '>', time, 'and so is a cooldown that is running';
  is $seen->{agent}{state}, 'failing', 'the agent is recorded as failing';
  is $board->{last_exit}, 3, 'the exit of the run is on disk';
  ok defined $board->{last_run}, 'and when it ran';
  ok defined $board->{hash}, 'and the fingerprint of the board';
  is_deeply board_of($s), $board, 'nothing is written to the state after the release';
  is_deeply agent_of($s), $seen->{agent}, 'nor to the record of the agent';
  ok !foundation($s)->_lock_held( $s->{repo} ), 'the lock is free after the pass';
};

subtest 'a run that did not fail: what it clears is cleared before the lock is released' => sub {
  my $s = scene(
    state => { cooldown_level => 2, cooldown_until => 1, last_error => 'rate limit',
               last_result => { outcome => 'an older run' } },
    agent => { state => 'failing', failing_since => time - 600, next_attempt => 1,
               last_error => 'rate limit' },
  );
  my ( $res, $seen ) = seen_at_release($s);

  is $res->{outcome}, 'idle', 'the pass ends idle';
  is runs_of($s), 1, 'and the agent ran once';
  ok $seen->{released}, 'the lock was released';
  ok $seen->{held}, 'and was still held when the state was read';
  my $board = $seen->{board};
  is $board->{cooldown_level}, 0, 'the cooldown level is back at 0 on disk';
  is $board->{cooldown_until}, 0, 'and no cooldown is running';
  ok !exists $board->{last_error}, 'the error of the run before is gone';
  ok !exists $board->{last_result}, 'and so is its report';
  is $seen->{agent}{state}, 'ok', 'the agent is recorded as working again';
  is $board->{last_exit}, 0, 'the exit of the run is on disk';
  ok defined $board->{last_run}, 'and when it ran';
  ok defined $board->{hash}, 'and the fingerprint of the board';
  is_deeply board_of($s), $board, 'nothing is written to the state after the release';
  is_deeply agent_of($s), $seen->{agent}, 'nor to the record of the agent';
};

# The next tick, the moment the lock is free.
sub next_tick_at_release {
  my ( $s ) = @_;
  my $next;
  my $res = one_pass( $s, sub {
    my ( $release ) = @_;
    $release->();
    $next = foundation($s)->_process_repo( $s->{repo} );
    return;
  } );
  return ( $res, $next );
}

subtest 'a tick that takes the lock right after a failed run starts no agent' => sub {
  my $s = scene( command => 'exit 3' );
  my ( $res, $next ) = next_tick_at_release($s);

  is $res->{outcome}, 'common-error', 'the pass ends in a common error';
  is $next->{outcome}, 'skipped', 'the next tick skips the board';
  like $next->{reason} // '', qr/\Athe board is in cooldown for \d+s\z/,
    'because it is in cooldown';
  is runs_of($s), 1, 'and the agent ran once, not twice';
  is board_of($s)->{cooldown_level}, 1, 'the cooldown grew once';
};

subtest 'a tick that takes the lock right after a run on a quiet board finds it unchanged' => sub {
  # Its one card is done: nothing is actionable, and only a board that moved
  # since the last pass is taken up at all.
  my $s = scene( status => 'done' );
  my ( $res, $next ) = next_tick_at_release($s);

  isnt $res->{outcome}, 'skipped', 'the pass took the board up: it had never seen it';
  is $next->{outcome}, 'skipped', 'the next tick skips the board';
  is $next->{reason}, 'no board change and no actionable tasks',
    'because the fingerprint of the board is on disk';
  is runs_of($s), 1, 'and the agent ran once, not twice';
};

subtest 'a state that cannot be written still leaves the board unlocked' => sub {
  my $s     = scene( command => 'exit 3' );
  my $set   = \&App::karr::Foundation::State::_state_set;
  my $error = do {
    no warnings 'redefine';
    local *App::karr::Foundation::State::_state_set = sub {
      my ( undef, undef, %kv ) = @_;
      die "no space left for the state\n" if exists $kv{last_exit};
      return $set->(@_);
    };
    eval { one_pass($s); 1 } ? undef : $@;
  };

  like $error // '', qr/\Ano space left for the state$/, 'the error reaches the caller';
  ok !foundation($s)->_lock_held( $s->{repo} ), 'and the lock is free';
  ok !$s->{repo}->child('.karr.lock')->exists, 'its file is gone';
  is board_of($s)->{cooldown_level}, 1, 'the cooldown written before it stands';
};

done_testing;
