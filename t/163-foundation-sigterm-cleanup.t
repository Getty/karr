#!/usr/bin/env perl
use strict;
use warnings;

# Ticket #163. Foundation installed no SIGTERM handler. Stop it
# mid-drain -- systemd TimeoutStopSec, a deploy, an operator's kill --
# and the agent survived, reparented to init, while .karr.lock named the
# foundation's now-dead pid and the next tick started a second agent.
#
# The fix has two halves:
#   - Foundation::run installs SIGTERM/INT/HUP handlers that kill the
#     live agent's process group and force-release the lock.
#   - the lock now records the work (an open fd, plus pid/pgid as
#     evidence), so the handler can find and clean it up.
#
# This test exercises the handler end-to-end. We fork a driver child
# that imports Foundation, installs the SIGTERM handler, drives an
# agent through _run_command (so the agent is in its own process
# group, the same shape production leaves), then sends SIGTERM to
# itself. We then check from the parent:
#   1. the agent is gone (it would have been reparented to init without
#      the handler, and would still be running);
#   2. .karr.lock is gone (the handler force-released it);
#   3. a fresh foundation instance reports the lock free.
#
# The agent writes its own pid into the repo before it execs into the
# sleep, and that is how the parent finds it. It used to scan /proc for a
# child of the driver running "sleep 30", which only works on Linux's
# /proc: on FreeBSD the directory is empty, and the BAIL_OUT that followed
# stopped the whole suite and left the driver running (k350).

use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use POSIX qw( WNOHANG SIGTERM );
use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use lib "t/lib";
use TestProc qw( proc_running );

sub reap_or_kill {
    my ($pid) = @_;
    # waitpid(2) with WNOHANG: if the child has exited, $w is the pid
    # (or 0 if still alive, -1 on error). A handler that called
    # POSIX::_exit has already produced a status for us; we just want
    # to collect it without the WNOHANG-vs-blocking race that would
    # otherwise be the test's own failure mode.
    my $w = waitpid( $pid, WNOHANG );
    return 1 if $w > 0 || $w < 0;
    kill 'KILL', $pid;
    waitpid( $pid, 0 );
    return 1;
}

# A script the driver child runs. We write it to a tempdir and exec it
# so that the test process itself is not exposed to the SIGTERM -- the
# handler runs in the driver only, and the test process just observes.
sub write_driver_script {
    my ( $dir, $repo_str ) = @_;
    my $lib = path('lib')->absolute->stringify;
    my $script = path($dir)->child('driver.pl');
    $script->spew_utf8(<<PERL);
use strict;
use warnings;
use lib '$lib';
use App::karr::Foundation;
use Path::Tiny qw( path );
my \$repo = path("$repo_str");
my \$f    = App::karr::Foundation->new( _config_data => {} );
\$f->_install_signal_handlers;
\$f->_acquire_lock( \$repo );
# _run_command is what production uses; it sets _live_agent on the
# foundation and gives the agent its own process group, which is the
# invariant the handler relies on. We call it inline here, not from
# _drain_repo, so the only thing that can stop this driver is SIGTERM.
# The agent runs in the repo, so agent.pid lands there; exec keeps the pid.
my \$start = time;
my ( \$code, \$out ) = \$f->_run_command( \$repo, { max_runtime => 60 },
    'echo \$\$ > agent.pid; exec sleep 30' );
my \$elapsed = time - \$start;
# This line is only printed if SIGTERM did NOT fire -- if it did, the
# handler's POSIX::_exit(143) replaces the run before we get here.
print "DRAIN_FINISHED code=\$code elapsed=\$elapsed\\n";
exit 0;
PERL
    return $script;
}

subtest 'SIGTERM to the foundation kills its agent and releases the lock' => sub {
    my $scratch = path( tempdir( CLEANUP => 1 ) );
    my $repo    = path( tempdir( CLEANUP => 1 ) );

    my $script = write_driver_script( $scratch, "$repo" );

    # The driver reads from /tmp/sentinel so the parent can know when it
    # has reached the agent-running state.
    my $sentinel = $scratch->child('sentinel');
    my $driver_out = $scratch->child('driver.out');
    open( my $sentinel_fh, '>', "$sentinel" ) or die "open sentinel: $!";

    my $driver_pid = fork // die "fork driver: $!";
    if ( $driver_pid == 0 ) {
        # child driver
        open( STDOUT, '>', "$driver_out" ) or die "open stdout: $!";
        $| = 1;
        # Touch the sentinel so the parent knows we are past module
        # import. The parent polls the sentinel's existence + mtime.
        close $sentinel_fh;
        exec { $^X } ( $^X, "$script" ) or die "exec: $!";
    }
    close $sentinel_fh;

    # Wait for the driver to actually be running the agent.
    my $deadline = time + 15;
    while ( time < $deadline ) {
        last if -e $sentinel && -M $sentinel < -M $script;
        select undef, undef, undef, 0.05;
    }
    ok -e $sentinel, 'driver reached its post-import state';

    # Find the agent: the pid it wrote into the repo the driver runs it
    # in. The driver is a fresh perl that loads the whole foundation
    # first, so this is the wait for the driver as well.
    my $agent_pid;
    my $pid_file = $repo->child('agent.pid');
    $deadline = time + 15;
    while ( time < $deadline && !$agent_pid ) {
        my $content = -e $pid_file ? eval { $pid_file->slurp_utf8 } : undef;
        # Whole line only: the redirection creates the file before echo
        # writes into it.
        ($agent_pid) = ( $content // '' ) =~ /\A([0-9]+)\n\z/;
        select undef, undef, undef, 0.05 unless $agent_pid;
    }

    # Without an agent there is no handler to exercise -- but the driver
    # is still running and holds the lock, so it is stopped below all the
    # same rather than left behind (a BAIL_OUT here used to orphan it).
    ok $agent_pid, 'found the agent process running under the driver'
        or diag 'the driver never got its agent to write agent.pid';

    ok $agent_pid && kill( 0, $agent_pid ), 'agent is alive before SIGTERM';

    # SIGTERM the driver -- the handler should run, kill the agent's
    # group, force-release the lock, and exit 143.
    kill 'TERM', $driver_pid;

    # Wait for the driver to actually exit (handler runs synchronously
    # in the signal delivery, then POSIX::_exit). Give it a moment.
    my $w = 0;
    $deadline = time + 5;
    while ( time < $deadline ) {
        $w = waitpid( $driver_pid, WNOHANG );
        last if $w > 0;
        select undef, undef, undef, 0.05;
    }
    if ( !$w ) {
        diag 'driver did not exit within 5s of SIGTERM -- signal handler stalled';
        kill 'KILL', $driver_pid;
        waitpid( $driver_pid, 0 );
    }

    my $driver_status = $? >> 8;
    is $driver_status, 143,
        'driver exited 128+SIGTERM (the conventional signal-death code)'
        or diag "driver exited with status $driver_status -- handler did not run";

    # Give the kernel a moment to actually reap the agent.
    my $end = time + 3;
    my $still_alive = 0;
    while ( $agent_pid && time < $end ) {
        $still_alive = proc_running($agent_pid) ? 1 : 0;
        last unless $still_alive;
        select undef, undef, undef, 0.05;
    }
    ok $agent_pid && !$still_alive, 'the agent was killed by the SIGTERM handler'
        or diag "agent @{[ $agent_pid // 'never found' ]} survived SIGTERM to the foundation";

    # And .karr.lock is gone -- the handler called _force_release_lock.
    ok !$repo->child('.karr.lock')->exists,
        '.karr.lock is unlinked by the handler, not left for the next tick'
        or diag '.karr.lock was left behind -- the next tick would skip the board';

    # A fresh foundation instance reports the board free.
    require App::karr::Foundation;
    my $f_fresh = App::karr::Foundation->new( _config_data => {} );
    ok !$f_fresh->_lock_held( $repo ),
        'a fresh tick sees the lock free -- the next drain will run';

    # Cleanup in case the agent is still in the process of dying.
    kill 'KILL', $agent_pid if $agent_pid && kill( 0, $agent_pid );
};

done_testing;