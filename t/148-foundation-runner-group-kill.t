#!/usr/bin/env perl
use strict;
use warnings;

# Ticket #148. Foundation::Runner::_run_command used to kill only the shell
# it exec'd: `kill 'TERM', $pid; waitpid $pid, 0`. When the agent's command
# string had a pipeline, a `;` or a `&`, the real agent was the shell's
# *child*, not the shell itself. Killing the shell reparented the agent to
# init, waitpid reaped the (now dead) shell, and the agent ran unbounded
# against the board. Concretely: t/33-foundation-run.t used to leave a
# `sleep 30` behind on every run of the suite, because the test's own
# `sleep 30` was the agent.
#
# The fix is a process group around the agent, with the timeout signalling
# the group rather than the pid. setpgid(0,0) in the child puts the agent
# in a group whose pgid is its own pid; the parent signals that group with
# kill 'TERM', -$pid. SIGTERM is catchable so we give it 2s, then SIGKILL
# the same group.
#
# The test below reproduces the original failure shape with a command
# whose shell forks before exec: `sleep 30 & exec sleep 30`. Without the
# fix, the backgrounded `sleep 30` is reparented to init and survives the
# runner. With the fix, both the shell and its backgrounded child are in
# the same process group (because they were forked before setpgid(0,0) ran
# in the grandchild), and the SIGTERM/SIGKILL pair reaches both.
#
# The agent writes down its own pid ($$, which exec keeps) and the
# backgrounded sleep's ($!) in the directory it runs in; the test reads a
# process group with getpgrp(PID), which is getpgid(2), and liveness with
# kill 0. It used to scan /proc for them instead, and /proc is
# Linux-shaped where it exists at all: on FreeBSD the directory is there
# and empty, so the agent was never found and the orphan check passed
# without looking (k350).

use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use POSIX qw( WNOHANG );
use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use lib "t/lib";
use TestProc qw( proc_running );

use App::karr::Foundation;

# A pid the agent wrote with `echo`, once the whole line is there: the
# shell's redirection creates the file before echo writes into it.
sub read_pid {
    my ($file) = @_;
    return unless -e $file;
    my $content = eval { $file->slurp_utf8 } // return;
    return $content =~ /\A([0-9]+)\n\z/ ? $1 : undef;
}

sub wait_for_pid {
    my ( $file, $max ) = @_;
    my $end = time + $max;
    while ( time < $end ) {
        my $pid = read_pid($file);
        return $pid if $pid;
        select undef, undef, undef, 0.05;
    }
    return;
}

# A killed process stays visible to kill 0 until whoever inherited it
# reaps it, so give that a moment. A stranger handed the same pid within
# these few seconds could only make this fail, never pass.
sub gone_within {
    my ( $pid, $max ) = @_;
    my $end = time + $max;
    while ( time < $end ) {
        return 1 unless proc_running($pid);
        select undef, undef, undef, 0.05;
    }
    return 0;
}

sub reap_wait {
    my ( $pid, $max ) = @_;
    # The runner already reaped its child. We are reaping what *we* forked,
    # which is the test process's own background helpers.
    my $end = time + $max;
    while ( time < $end ) {
        my $w = waitpid( $pid, WNOHANG );
        return 1 if $w > 0 || $w < 0;
        select undef, undef, undef, 0.05;
    }
    kill 'KILL', $pid;
    waitpid( $pid, 0 );
    return 1;
}

subtest 'backgrounded sleep is killed by the timeout, not reparented to init' => sub {
    my $repo = path( tempdir( CLEANUP => 1 ) );

    # The agent: a shell that forks a sleep into the background, then
    # execs a foreground sleep. The backgrounded sleep is the regression
    # we want to see killed -- under the old code it was reparented to
    # init and lived for 30s after the runner returned.
    my $cmd = 'sleep 30 & echo $! > bg.pid; exec sleep 30';

    my $f = App::karr::Foundation->new( _config_data => {} );
    my $start = time;
    my ( $code, $out ) = $f->_run_command(
        $repo, { max_runtime => 1 }, $cmd,
    );
    my $elapsed = time - $start;

    # The runner should report SIGTERM death and have killed the agent
    # promptly -- not waited 30s for the foreground sleep to finish.
    is $code, 143, 'timed-out run reports 128+SIGTERM';
    ok $elapsed < 10, "killed promptly (took ${elapsed}s)"
        or diag "the runner waited the full sleep -- group kill is broken";

    # The bug-shaped check: the sleep the agent backgrounded must not
    # outlive the run. Under the old code it was still running, now a child
    # of init, for the rest of its 30 seconds.
    my $bg_pid = read_pid( $repo->child('bg.pid') );
    ok $bg_pid, 'the agent wrote down the pid of the sleep it backgrounded'
        or diag 'without it there is nothing to look for';

    SKIP: {
        skip 'no backgrounded sleep to look for', 1 unless $bg_pid;
        ok gone_within( $bg_pid, 5 ),
            "the backgrounded sleep ($bg_pid) did not outlive the run"
            or do {
                diag "pid $bg_pid is still running -- the group kill missed it";
                kill 'KILL', $bg_pid;
            };
    }
};

# Group identity: the agent's pgid must equal its own pid, because the
# runner relies on `kill 'TERM', -$pgid` to signal the whole group. We
# spawn the runner, read the group of the pid the agent wrote down while
# it is alive, and confirm pgid == pid.
subtest 'runner puts the agent in a process group whose pgid is its own pid' => sub {
    my $repo = path( tempdir( CLEANUP => 1 ) );
    # $$ in the shell is the pid the runner forked; exec keeps it.
    my $cmd  = 'echo $$ > agent.pid; exec sleep 5';

    # Fork a child that drives the runner; the parent watches the agent.
    my $driver_pid = fork // die "fork driver: $!";
    if ( $driver_pid == 0 ) {
        # child driver
        my $f = App::karr::Foundation->new( _config_data => {} );
        $f->_run_command( $repo, { max_runtime => 8 }, $cmd );
        exit 0;
    }

    my $agent_pid = wait_for_pid( $repo->child('agent.pid'), 5 );

    ok $agent_pid, 'found the agent process'
        or diag 'the agent the driver started never wrote agent.pid';

    SKIP: {
        skip 'no agent to inspect', 2 unless $agent_pid;

        my $pgid = getpgrp($agent_pid);
        is $pgid, $agent_pid,
            "agent's pgid equals its own pid ($agent_pid); runner can signal the group"
            or diag "agent $agent_pid has pgid $pgid -- group kill would miss";

        # And it is not the test's group -- the runner has to create a
        # *new* group, not inherit ours, otherwise SIGTERM to the group
        # would also signal the test.
        isnt $pgid, getpgrp(), 'agent is in a new group, not the test\'s';
    }

    # Stop the agent instead of leaving its sleep behind, then let the
    # driver finish. An agent that got no group of its own leaves no group
    # -$agent_pid to signal: a no-op then, never a signal to ours.
    kill 'TERM', -$agent_pid if $agent_pid;
    reap_wait( $driver_pid, 10 );
};

done_testing;
