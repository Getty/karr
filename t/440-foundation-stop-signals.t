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
use TestProc qw( proc_running );
use Path::Tiny qw( path tempdir );
use POSIX qw( WNOHANG );

use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;

# Ticket k440. SIGTERM, SIGINT and SIGHUP had a handler on the drain only: it
# was installed after the hub commands had returned and after the overview
# fallback had made its coordinator call. The agent runs in a process group of
# its own and the board lock is a flock on the foundation's descriptor, so a
# foundation stopped on one of those paths died of the signal, left its command
# running under init and the board free -- and the next tick started a second
# one in the same tree.
#
# What is pinned here, for each path that starts a command outside the drain:
# a stop signal ends the foundation the way it ends a drain (t/186, t/33) --
# the command's whole process group is gone, the lock file is removed, and the
# exit code is 128 + the signal number.
#
#   1. `karr-foundation chain` while a step's command runs, once per signal.
#   2. the coordinator call of a tick on which no board runs an agent.
#   3. the coordinator call at the end of `karr-foundation chain`.
#
# What a chain step that was stopped this way should become is not pinned: the
# step is left as the executor had it, and the test only says what that was.
#
# Every scene is a real karr-foundation process, because the handler ends in
# _exit and the exit status of the process is half of what is asserted.

my $LIB  = path('lib')->absolute->stringify;
my $FBIN = path('bin/karr-foundation')->absolute->stringify;

$ENV{HOME} = tempdir( CLEANUP => 1 )->stringify;

my %SIGNUM = ( TERM => POSIX::SIGTERM(), INT => POSIX::SIGINT(), HUP => POSIX::SIGHUP() );

# Nothing here assumes a second is enough for anything: a foundation gets this
# long to have its command running, this long to be gone after the signal, and
# the command's group this long to be gone after that.
my $START = 120;
my $STOP  = 60;
my $GONE  = 30;

# The command every scene runs. It backgrounds a child and waits on it, so the
# child is a child of /bin/sh and not of the runner: it survives anything short
# of a signal to the process group. The line it prints names both pids, and the
# runner tees it into .karr.log -- so a test that has read it there knows the
# two pids and that the foundation is past its fork and reading the command's
# output. The START line logs the template, which holds no digits there.
my $COMMAND = q{sleep 300 & echo "k440-up-$$-$!"; wait};

my @KEEP;    # tempdirs vanish with their object

sub make_repo {
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  system( 'git', '-C', "$dir", 'init', '-q' ) == 0 or die 'git init';
  system( 'git', '-C', "$dir", 'config', 'user.email', 'fleet@example.com' ) == 0 or die;
  system( 'git', '-C', "$dir", 'config', 'user.name', 'Fleet' ) == 0 or die;
  return $dir;
}

sub chain_store {
  my ( $hub ) = @_;
  return App::karr::Foundation::ChainStore->new(
    git => App::karr::Git->new( dir => "$hub" ) );
}

# A config directory per scene, so agents.state and assignment.yml are the
# scene's own.
sub write_config {
  my ( $body ) = @_;
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $file = $dir->child('config.yml');
  $file->spew_utf8( $body );
  return $file;
}

sub coordinator_config {
  my ( $hub, @dirs ) = @_;
  return write_config(
      "hub: $hub\n"
    . ( @dirs ? "dirs:\n" . join( '', map { "  - $_\n" } @dirs ) : '' )
    . "agents:\n  planner:\n    role: coordinator\n    command: '$COMMAND'\n" );
}

# Without a lock of its own: Path::Tiny's slurp takes one.
sub raw {
  my ( $file ) = @_;
  open my $fh, '<', "$file" or return '';
  local $/;
  my $text = <$fh>;
  close $fh;
  return $text // '';
}

sub command_pids {
  my ( $dir ) = @_;
  return raw( path($dir)->child('.karr.log') ) =~ /^k440-up-([0-9]+)-([0-9]+)$/m;
}

sub start_foundation {
  my ( $cfg, $out, @args ) = @_;
  my $pid = fork // die "fork: $!";
  return $pid if $pid;
  open STDIN,  '<', '/dev/null' or POSIX::_exit(120);
  open STDOUT, '>', "$out"      or POSIX::_exit(120);
  open STDERR, '>&', \*STDOUT   or POSIX::_exit(120);
  { no warnings 'exec'; exec { $^X } $^X, "-I$LIB", $FBIN, '--config', "$cfg", @args; }
  POSIX::_exit(121);
}

# Start karr-foundation, wait until its command runs in $dir, send the signal,
# and collect what is left. Whatever of the command is still alive at the end
# is killed here, so a red run leaves nothing behind either.
sub stop_scene {
  my ( %a ) = @_;
  my $out = path( $a{cfg} )->sibling('foundation.out');
  my $pid = start_foundation( $a{cfg}, $out, @{ $a{args} } );
  my %r   = ( out => $out );

  my $reaped = 0;
  my $end    = time + $START;
  while ( 1 ) {
    @r{qw( agent grand )} = command_pids( $a{dir} );
    last if $r{agent};
    if ( waitpid( $pid, WNOHANG ) > 0 ) {
      ( $reaped, $r{status} ) = ( 1, $? );
      last;
    }
    last if time >= $end;
    select undef, undef, undef, 0.1;
  }

  if ( $r{agent} ) {
    $r{before} = [ grep { proc_running($_) } @r{qw( agent grand )} ];
    kill $a{signal}, $pid;
    $end = time + $STOP;
    until ( $reaped ) {
      if ( waitpid( $pid, WNOHANG ) > 0 ) {
        ( $reaped, $r{status}, $r{left} ) = ( 1, $?, 1 );
        last;
      }
      last if time >= $end;
      select undef, undef, undef, 0.05;
    }
  }
  unless ( $reaped ) {
    kill 'KILL', $pid;
    waitpid $pid, 0;
    $r{status} = $?;
    # It may have started its command between the last look and the kill.
    @r{qw( agent grand )} = command_pids( $a{dir} ) unless $r{agent};
  }

  my @pids = grep { $_ } @r{qw( agent grand )};
  my @alive = @pids;
  $end = time + $GONE;
  while ( $r{before} ) {
    @alive = grep { proc_running($_) } @pids;
    last if !@alive || time >= $end;
    select undef, undef, undef, 0.05;
  }
  $r{alive} = [@alive];
  kill 'KILL', grep { proc_running($_) } @pids;
  return \%r;
}

my $PROBE = App::karr::Foundation->new( _config_data => {} );

sub stopped_like_a_drain {
  my ( $r, $dir, $signal ) = @_;
  my $said = sub { diag "karr-foundation printed:\n" . raw( $r->{out} ) };

  unless ( $r->{agent} && $r->{before} ) {
    fail 'karr-foundation had its command running';
    $said->();
    return;
  }
  is scalar @{ $r->{before} }, 2,
    'the command and the child it backgrounded are alive before the signal';

  ok $r->{left}, "karr-foundation ended within $STOP s of SIG$signal" or $said->();
  is $r->{status} & 127, 0, 'it exited rather than dying of the signal';
  is $r->{status} >> 8, 128 + $SIGNUM{$signal},
    'with 128 + the signal number, as a stopped drain does';

  is_deeply $r->{alive}, [], 'no process of the command\'s group is left'
    or diag "still alive after $GONE s: @{ $r->{alive} } "
          . "(command $r->{agent}, its child $r->{grand})";

  ok !path($dir)->child('.karr.lock')->exists, 'the lock file is removed';
  ok !$PROBE->_lock_held( path($dir) ), 'and a fresh tick finds the lock free';
  return;
}

# ---------------------------------------------------------------------------
# 1. karr-foundation chain, a step's command running
# ---------------------------------------------------------------------------

for my $signal (qw( TERM INT HUP )) {
  subtest "SIG$signal during 'karr-foundation chain' takes the step's command with it" => sub {
    my $repo = make_repo();
    my $hub  = make_repo();
    chain_store($hub)->write_chain( [
      { id => 1, kind => 'shell', repo => "$repo", command => $COMMAND },
    ] );

    my $r = stop_scene(
      cfg    => write_config("hub: $hub\n"),
      args   => ['chain'],
      dir    => $repo,
      signal => $signal,
    );
    stopped_like_a_drain( $r, $repo, $signal );

    my $step = chain_store($hub)->step(1) || {};
    note 'the stopped step is left in state ' . ( $step->{state} // '(none)' )
       . ' -- what it should become is not decided here';
  };
}

# ---------------------------------------------------------------------------
# 2. The coordinator call of a tick on which no board runs an agent
# ---------------------------------------------------------------------------

subtest 'SIGTERM during the coordinator call of a tick takes the agent with it' => sub {
  my $hub  = make_repo();
  my $repo = make_repo();
  # A board nobody has routed: no .karr, no assignment. No board runs an agent,
  # so the tick prints the overview and makes its one call.
  my $store = App::karr::BoardStore->new( git => App::karr::Git->new( dir => "$repo" ) );
  $store->save_task( App::karr::Task->new(
    id => $store->allocate_next_id, title => 'a card', status => 'todo' ) );

  my $r = stop_scene(
    cfg    => coordinator_config( $hub, $repo ),
    args   => [],
    dir    => $hub,
    signal => 'TERM',
  );
  stopped_like_a_drain( $r, $hub, 'TERM' );
  like raw( $r->{out} ), qr/calling the coordination agent 'planner'/,
    'it was the coordination agent that was running';
};

# ---------------------------------------------------------------------------
# 3. The coordinator call at the end of karr-foundation chain
# ---------------------------------------------------------------------------

subtest "SIGTERM during the coordinator call of 'karr-foundation chain' takes the agent with it" => sub {
  my $hub = make_repo();
  # A kind: plan step is not executed: it records that the planner is wanted,
  # and the chain command calls it once the executor is through.
  chain_store($hub)->write_chain( [ { id => 1, kind => 'plan', note => 'what next?' } ] );

  my $r = stop_scene(
    cfg    => coordinator_config($hub),
    args   => ['chain'],
    dir    => $hub,
    signal => 'TERM',
  );
  stopped_like_a_drain( $r, $hub, 'TERM' );
  like raw( $r->{out} ), qr/calling the coordination agent 'planner'/,
    'it was the coordination agent that was running';
};

done_testing;
