#!/usr/bin/env perl
use strict;
use warnings;

# Ticket k352. Stopping an agent is SIGTERM to its process group, up to two
# seconds of grace, then SIGKILL -- in Runner's timeout path and in
# Foundation's shutdown handler alike. The grace loops asked kill(0, $pid)
# whether the agent was gone. The agent is the stopping process's own child,
# and a child that has exited but is not reaped yet is a zombie, which still
# answers kill 0: so every stop ran the whole grace, even for an agent that
# died the moment it got SIGTERM. Both now share Runner::_stop_agent, which
# reaps with waitpid(WNOHANG) and ends the grace once the group is empty.
#
# The grace is measured from the moment the stop begins, not from the start
# of the run, so a slow fork or a late alarm cannot hide it. The old loop
# waited until time() had passed int(time) + 2 -- never less than one whole
# second -- so the bound below is red against it on any machine; a machine
# that cannot deliver SIGTERM to a sleep and reap it in 0.75 s fails here too,
# which is the limit this file states.

use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use POSIX qw( WNOHANG );
use Time::HiRes ();
use Path::Tiny qw( path tempdir );
use lib 't/lib';
use TestProc qw( proc_running );

use App::karr::Foundation;

my $FAST = 0.75;

# Run $command with a one-second max_runtime and return its exit code, the
# repo, and the seconds between the TIMEOUT line (written right before the
# stop) and _run_command's return.
sub timed_out_run {
  my ( $command ) = @_;
  my $f    = App::karr::Foundation->new( _config_data => {} );
  my $repo = tempdir( CLEANUP => 1 );

  my $stop_began;
  my $orig = \&App::karr::Foundation::_append_log;
  no warnings 'redefine';
  local *App::karr::Foundation::_append_log = sub {
    $stop_began = Time::HiRes::time() if $_[2] =~ /\ATIMEOUT /;
    goto &$orig;
  };
  use warnings 'redefine';

  my ( $code ) = $f->_run_command( $repo, { max_runtime => 1 }, $command );
  my $grace = defined $stop_began ? Time::HiRes::time() - $stop_began : undef;
  return ( $code, $repo, $grace );
}

subtest 'Runner timeout: an agent that dies on SIGTERM ends the grace at once' => sub {
  my ( $code, $repo, $grace ) = timed_out_run('exec sleep 30');
  is $code, 143, 'the run is reported as 128+SIGTERM';
  ok defined $grace, 'the run took the timeout path' or return;
  cmp_ok $grace, '<', $FAST,
    sprintf( 'the stop took %.2fs, not the two-second grace', $grace )
    or diag 'the agent was a zombie the grace loop could not tell from a live one';
  is waitpid( -1, WNOHANG ), -1, 'the agent was reaped, nothing is left over';
};

subtest 'Runner timeout: an agent that ignores SIGTERM still gets SIGKILL' => sub {
  # trap '' is inherited across exec: the sleep ignores SIGTERM.
  my ( $code, $repo, $grace ) = timed_out_run(q{trap '' TERM; exec sleep 30});
  is $code, 143, 'the run is reported as 128+SIGTERM';
  ok defined $grace, 'the run took the timeout path' or return;
  cmp_ok $grace, '>=', 1, sprintf( 'it got its grace first (%.2fs)', $grace );
  cmp_ok $grace, '<', 10, 'and was killed after it';
  is waitpid( -1, WNOHANG ), -1, 'the agent was reaped, nothing is left over';
};

subtest 'Runner timeout: a grandchild that outlives the agent is not cut short' => sub {
  # The agent dies on SIGTERM at once; its backgrounded subshell ignores it.
  # Ending the grace with the agent would skip the SIGKILL the grandchild
  # needs -- it has to wait for the whole group.
  my ( $code, $repo, $grace ) = timed_out_run(
    q{( trap '' TERM; exec sleep 30 ) & echo $! > grandchild.pid; exec sleep 30});
  is $code, 143, 'the run is reported as 128+SIGTERM';
  ok defined $grace, 'the run took the timeout path' or return;
  my ($gc) = ( eval { $repo->child('grandchild.pid')->slurp_utf8 } // '' ) =~ /\A([0-9]+)\n\z/;
  ok $gc, 'the grandchild wrote its pid' or return;
  cmp_ok $grace, '>=', 1, sprintf( 'the grace waited for the grandchild (%.2fs)', $grace );
  my $end = time + 3;
  select undef, undef, undef, 0.05 while proc_running($gc) && time < $end;
  ok !proc_running($gc), 'the grandchild got its SIGKILL'
    or do { diag "grandchild $gc survived the stop"; kill 'KILL', $gc };
};

subtest 'shutdown handler: SIGTERM to foundation does not wait out the grace' => sub {
  # _handle_shutdown_signal ends in POSIX::_exit, so it runs in a driver
  # process, the way t/163 drives it: the driver starts an agent through
  # _run_command, the agent writes its pid, and this process TERMs the driver.
  my $repo = tempdir( CLEANUP => 1 );
  my $lib  = path('lib')->absolute->stringify;
  my $driver = fork // die "fork: $!";
  if ( $driver == 0 ) {
    exec { $^X } $^X, "-I$lib", '-MApp::karr::Foundation', '-MPath::Tiny=path', '-e', <<'PERL', "$repo";
my $repo = path( $ARGV[0] );
my $f = App::karr::Foundation->new( _config_data => {} );
$f->_install_signal_handlers;
$f->_acquire_lock($repo);
$f->_run_command( $repo, { max_runtime => 60 }, 'echo $$ > agent.pid; exec sleep 30' );
exit 0;
PERL
    die "exec: $!";
  }

  my $agent;
  my $end = time + 20;
  while ( !$agent && time < $end ) {
    ($agent) = ( eval { $repo->child('agent.pid')->slurp_utf8 } // '' ) =~ /\A([0-9]+)\n\z/;
    select undef, undef, undef, 0.05 unless $agent;
  }
  ok $agent, 'the driver started its agent';

  my $sent = Time::HiRes::time();
  kill 'TERM', $driver;
  my $w = 0;
  $end = time + 10;
  until ( ( $w = waitpid( $driver, WNOHANG ) ) > 0 || time > $end ) {
    select undef, undef, undef, 0.01;
  }
  my $took = Time::HiRes::time() - $sent;
  unless ( $w > 0 ) {
    kill 'KILL', $driver;
    waitpid( $driver, 0 );
  }
  is $? >> 8, 143, 'the driver exited 128+SIGTERM through the handler';
  cmp_ok $took, '<', $FAST,
    sprintf( 'the handler stopped its agent in %.2fs, not the two-second grace', $took )
    or diag 'the handler waited on a zombie it could already have reaped';
  ok !( $agent && proc_running($agent) ), 'the agent is gone'
    or kill 'KILL', $agent;
  ok !$repo->child('.karr.lock')->exists, 'and the lock was released';
};

done_testing;
