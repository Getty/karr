#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
# A t/lib helper before any App::karr module (k402): the guard and the
# retry-pause override only reach code compiled after them. The last block
# runs a tick over plain directories, which discovery would otherwise walk up
# from into whatever repository encloses the temporary directory.
use TestGit ();

# karr-foundation: how the runner fails to start, or lose, an agent.
#
# One block per former test file (k402), each in a package of its own, with its
# header comment and ticket number. A block leaves %ENV as it found it.

# =========================================================================
# 122-foundation-runner-errors.t
# =========================================================================
{
    package K402::T122;
    use Test::More;
    local %ENV = %ENV;

# The fork override has to be in place before App::karr::Foundation::Runner is
# compiled, because a CORE::GLOBAL replacement only binds ops compiled after it.
# That is also why this lives in its own file: fork is unusable for the rest of
# the process afterwards, and the other error-message tests drive bin/karr
# through IPC::Open3.
our $FORK_FAILS;      # a package variable so the subtest below can localize it
our $LAST_CHILD_PID;  # ditto: how the parent below finds the real child to reap
our $AFTER_FORK;      # ditto: run in the parent before fork returns to the caller
our $IN_CHILD;        # ditto: run in the child before fork returns to the caller
BEGIN {
    *CORE::GLOBAL::fork = sub {
        return undef if $FORK_FAILS;
        my $pid = CORE::fork();
        $LAST_CHILD_PID = $pid if $pid;    # true only in the parent; child sees 0
        $AFTER_FORK->() if $pid && $AFTER_FORK;
        $IN_CHILD->() if defined $pid && !$pid && $IN_CHILD;
        return $pid;
    };
}

use Test::More;
use File::Temp qw( tempdir );
use POSIX ();
use Path::Tiny qw( path );

use App::karr::Foundation::Runner;

# Ticket #77. App::karr::Foundation::Runner reported the three ways starting an
# agent command can fail at the OS level with croak, so each one handed the
# operator a line and a file inside karr:
#
#   pipe failed: Too many open files at /.../lib/App/karr/Foundation/Runner.pm line 67.
#   fork failed: Resource temporarily unavailable at /.../Runner.pm line 70.
#   open log: Permission denied at /.../Runner.pm line 83.
#
# "The kernel refused you a process" is an operator's problem, not a bug report,
# so the errno has to survive and the call site has to go.
#
# The pipe case is the one not exercised here: making pipe(2) fail means
# exhausting the descriptor table, and the soft limit on a normal box is a
# million. It shares its single line of code shape with the two below.

{
    # Stands in for App::karr::Foundation. The Runner holds it weakly, so the
    # caller has to keep it alive -- $foundation below is not a spare variable.
    package FakeFoundation;
    sub new                 { bless {}, shift }
    sub _stream_to_terminal { 0 }
    sub _prompt_for         { '' }
    sub _append_log         { }
    sub _say_verbose        { }
    sub dry_run             { 0 }
}

my $foundation = FakeFoundation->new;
my $runner     = App::karr::Foundation::Runner->new( foundation => $foundation );

subtest 'a refused fork is reported without a karr source location' => sub {
    my $repo = path( tempdir( CLEANUP => 1 ) );

    local $FORK_FAILS = 1;
    eval { $runner->_run_command( $repo, { command => 'true', max_runtime => 5 } ) };
    my $err = $@;

    ok $err, 'the run fails';
    like $err, qr/^fork failed: /, 'and says which call refused';
    unlike $err, qr/ at \S+ line \d+/, 'no "at FILE line N." suffix'
        or diag "error was:\n$err";
    unlike $err, qr/Runner\.pm/, 'no karr module path'
        or diag "error was:\n$err";
    is scalar( grep { length } split /\n/, $err ), 1, 'exactly one line'
        or diag "error was:\n$err";
};

subtest 'a log file that cannot be opened is reported the same way' => sub {
    my $repo = path( tempdir( CLEANUP => 1 ) );
    # A directory where the log belongs: open '>>' fails with EISDIR whatever
    # the caller's privileges are, so this holds for root too. In a real run the
    # foundation's own _append_log reaches the same path first; the Runner still
    # owes a clean message for the case where it does not.
    $repo->child('.karr.log')->mkpath;

    # Unlike the subtest above, this one does not set $FORK_FAILS -- it does not
    # need to. Since ticket #147 the log is opened before the fork, so the
    # failure below happens with no child in existence at all.
    local $LAST_CHILD_PID;
    eval { $runner->_run_command( $repo, { command => 'true', max_runtime => 5 } ) };
    my $err = $@;

    ok $err, 'the run fails';
    like $err, qr/^open log /, 'and says it was the log';
    like $err, qr/\Q@{[ $repo->child('.karr.log') ]}\E/,
        'naming the file, which the croak never did';
    unlike $err, qr/ at \S+ line \d+/, 'no "at FILE line N." suffix'
        or diag "error was:\n$err";
    unlike $err, qr/Runner\.pm/, 'no karr module path'
        or diag "error was:\n$err";

    # Ticket #143 made this subtest reap the child the pre-#147 Runner forked
    # before it died here, because a child that failed before its exec left no
    # trace but Test::Builder's "Forked inside subtest, but subtest never
    # finished!" on the shared STDERR -- never a counted failure, so the file
    # stayed green regardless. Ticket #147 moved the log open in front of the
    # fork, so there is now nothing to reap, and that is what this pins: the
    # error above is raised with no agent started. The block below covers the leak itself.
    is $LAST_CHILD_PID, undef, 'the failure happened before any fork'
        or diag "a child was forked before the log open failed: $LAST_CHILD_PID";
    SKIP: {
        skip 'no process groups on MSWin32', 1 if $^O eq 'MSWin32';
        is waitpid( -1, POSIX::WNOHANG() ), -1, 'and no child of this process is left over'
            or diag 'the refused run left a child behind';
    }
    if ( defined $LAST_CHILD_PID ) {    # a regression must not litter the box
        kill 'KILL', $LAST_CHILD_PID;
        waitpid( $LAST_CHILD_PID, 0 );
    }
};
}

# =========================================================================
# 148-foundation-runner-child-leak.t
# =========================================================================
{
    package K402::T148;
    use Test::More;
    local %ENV = %ENV;

SKIP: {
    skip 'karr-foundation cannot run agents on MSWin32', 1 if $^O eq 'MSWin32';

# Ticket #147. App::karr::Foundation::Runner::_run_command owes a waitpid to
# every child it forks, and two calls that can throw sat between the two:
#
#   1. the parent opened .karr.log *after* the fork, so an unopenable log
#      croaked with the agent already exec'd;
#   2. the TIMEOUT line was appended to that log *before* the SIGTERM/SIGKILL,
#      so a log that went away during a run (the agent's own doing, e.g.)
#      skipped the only thing that stops a hung agent.
#
# Neither is fatal to the process, which is what makes it expensive:
# _run_command is called from _drain_repo, which App::karr::Foundation's
# _process_repo wraps in try/catch ("drain error in $repo") and _release_lock's
# the board anyway. The run continues to the next board, so every affected board
# leaves a live, unwatched agent behind and looks unlocked to the next tick.
#
# The fork override of the block above records the child in its own package
# variable, which this block reads.

use Test::More;
use POSIX qw( WNOHANG );
use Path::Tiny qw( tempdir );

use App::karr::Foundation;
use App::karr::Foundation::Runner;

# FakeFoundation is the one the block above defines: its _append_log never
# throws. The real one writes the START line to the very file the subtest below
# breaks and would die there first -- which is why this window was hard to see,
# not why it was safe: it is the Runner's own open that has to happen before the
# fork.

# Reap or kill whatever a regression leaves behind, so a failing run of this
# file does not also litter the machine. Only touches a pid that is still ours:
# once the library has reaped it, the number may belong to somebody else.
sub cleanup_child {
    my ($pid) = @_;
    return unless defined $pid;
    return if waitpid( $pid, WNOHANG ) != 0;
    kill 'KILL', $pid;
    waitpid( $pid, 0 );
}

subtest 'a log lost mid-run does not cost the agent its SIGTERM and its reap' => sub {
    # The reachable half: the log is writable when the run starts, so the
    # foundation's START line lands and the agent is forked -- and then the
    # agent itself replaces .karr.log with a directory and hangs past
    # max_runtime. The TIMEOUT append then fails, in the window between the tee
    # loop and the waitpid. `exec` in the command matters: without it /bin/sh
    # keeps the sleep as a grandchild that survives the kill, and this test
    # would litter the box.
    my $f    = App::karr::Foundation->new( _config_data => {} );
    my $repo = tempdir( CLEANUP => 1 );
    my $cmd  = 'rm -f .karr.log; mkdir .karr.log; exec sleep 30';

    local $K402::T122::LAST_CHILD_PID;
    # max_runtime counts from the moment fork returns in the parent, and a slow
    # host can spend all of it before the shell has touched the log -- which
    # leaves the log intact and nothing to test. So the parent is held in fork
    # until the agent has replaced it: the deadline then runs against an agent
    # that is known to be hanging over a broken log. Bounded, so an agent that
    # never gets there fails the assertions below instead of hanging the file.
    local $K402::T122::AFTER_FORK = sub {
        my $give_up = time + 60;
        select undef, undef, undef, 0.02
            until -d "$repo/.karr.log" || time >= $give_up;
    };
    my @warnings;
    my $ok = do {
        local $SIG{__WARN__} = sub { push @warnings, $_[0] };
        eval { $f->_run_command( $repo, { max_runtime => 1 }, $cmd ); 1 };
    };
    my $err = $@;

    ok !$ok, 'the broken log still fails the run for this board'
        or diag 'the run reported success over an unwritable log';
    like $err, qr/\.karr\.log/, 'and the error names the log';

    ok defined $K402::T122::LAST_CHILD_PID, 'the agent really was forked'
        or diag 'nothing forked -- this subtest is not exercising the window';

    SKIP: {
        skip 'nothing was forked', 3 unless defined $K402::T122::LAST_CHILD_PID;

        is waitpid( $K402::T122::LAST_CHILD_PID, WNOHANG ), -1,
            'the library reaped the agent: it is no longer a child of this process'
            or diag "pid $K402::T122::LAST_CHILD_PID is still ours -- alive, or a zombie";
        is kill( 0, $K402::T122::LAST_CHILD_PID ), 0, 'and it is not running any more'
            or diag "pid $K402::T122::LAST_CHILD_PID survived the run";
        ok scalar( grep { /cannot write .*\.karr\.log/ } @warnings ),
            'the TIMEOUT line it could not write is reported, not swallowed'
            or diag "warnings were:\n@warnings";
    }

    cleanup_child($K402::T122::LAST_CHILD_PID);
    is waitpid( -1, WNOHANG ), -1, 'no child of this process is left over'
        or diag 'the timed-out run left a child behind';
};
}
}

# =========================================================================
# 439-foundation-start-failure.t
# =========================================================================
{
    package K402::T439;
    use Test::More;
    local %ENV = %ENV;

SKIP: {
    skip 'karr-foundation cannot run agents on MSWin32', 1 if $^O eq 'MSWin32';

# Ticket k439. #147 (the block above) settled what the parent owes a child it
# forked. This is the child's half: between fork and exec it reported a failed
# chdir, dup or exec with die, and a die in a forked copy of the foundation
# does not end that copy. It unwound into the per-board catch of
# _process_repo ("drain error in ..."), and the child carried on as a second
# foundation: it wrote the failed board's state, then ran every later board of
# the tick -- so each of them got two agents at once -- and finally exited 0,
# which the parent read as a clean run of the board whose command never
# started.
#
# What is pinned: the child leaves through exec or _exit and no other way, the
# parent books the run with the exit code a shell gives a command it could not
# start (127) or could not execute (126), and says why on STDERR and in the
# board's log.
#
# Making chdir fail in the child alone needs the fork override of the first
# block: the repository is named by a relative path, and the child changes its
# own working directory before fork returns, so the path leads nowhere for it
# while the parent's log and state writes go on working.

use Test::More;
use Cwd qw( getcwd );
use POSIX ();
use Path::Tiny qw( path tempdir );

use App::karr::Foundation;

# Isolate HOME so nothing on the machine running the tests is read.
local $ENV{HOME} = tempdir( CLEANUP => 1 )->stringify;

# Runs $code with the working directory at $dir, and only ever comes back in
# the process that called it. A forked child that returns out of the library
# instead of leaving through exec or _exit would run the rest of this file as
# a second test process; it leaves here with 99, which is then the exit code
# its parent reads for the run and no assertion below accepts.
sub contained {
    my ( $dir, $code ) = @_;
    my $back = getcwd();
    my $pid  = $$;
    chdir "$dir" or die "chdir $dir: $!";
    my @warned;
    my @got = do {
        local $SIG{__WARN__} = sub { push @warned, $_[0] };
        eval { $code->() };
    };
    my $err = $@;
    POSIX::_exit(99) if $$ != $pid;
    chdir $back or BAIL_OUT("chdir back to $back: $!");
    return ( \@got, \@warned, $err );
}

# The length of an environment string execve(2) has to refuse, or undef where
# there is no telling. Linux refuses a single string above 32 pages whatever
# the total is (MAX_ARG_STRLEN); everywhere else one string longer than the
# whole of ARG_MAX does it.
sub oversized {
    my $limit = $^O eq 'linux'
        ? 32 * ( POSIX::sysconf( POSIX::_SC_PAGESIZE() ) // 0 )
        : POSIX::sysconf( POSIX::_SC_ARG_MAX() );
    return undef unless defined $limit && $limit > 0 && $limit <= 64 * 1024 * 1024;
    return $limit + 1;
}

subtest 'a repository that is gone at chdir time: exit 127, said once, and the child does not come back' => sub {
    my $work = tempdir( CLEANUP => 1 );
    my $name = "k439-gone-$$";
    $work->child($name)->mkpath;
    my $f = App::karr::Foundation->new( _config_data => {}, _stream_to_terminal => 0 );

    local $K402::T122::IN_CHILD = sub { chdir '/' };
    my ( $got, $warned, $err ) = contained( $work, sub {
        $f->_run_command( path($name), { max_runtime => 60 }, 'echo started' );
    } );
    my ( $code, $out ) = @$got;
    my $log = $work->child( $name, '.karr.log' )->slurp_utf8;

    is $err, '', 'the run does not throw';
    isnt $code, 99, 'the child did not return out of _run_command';
    is $code, 127, 'a command that could not be started exits 127';
    unlike $out // '', qr/started/, 'and it never ran';
    like $log, qr/START-FAILED chdir \Q$name\E: \S/, 'the board log says why'
        or diag "log was:\n$log";
    is scalar( grep { /cannot start the command in \Q$name\E: chdir \Q$name\E: \S/ } @$warned ), 1,
        'and so does STDERR, once'
        or diag "warnings were:\n@$warned";
    unlike $log . join( '', @$warned ), qr/ at \S+ line \d+/, 'with no karr source location';
    is waitpid( -1, POSIX::WNOHANG() ), -1, 'no child of this process is left over';
};

subtest 'an exec the kernel refuses: exit 126, said once, and the child does not come back' => sub {
    my $size = oversized();
    plan skip_all => "no way to make execve fail on $^O: ARG_MAX is unknown or too large to fill"
        unless defined $size;

    my $repo = tempdir( CLEANUP => 1 );
    my $f = App::karr::Foundation->new( _config_data => {}, _stream_to_terminal => 0 );

    # The prompt travels as $PROMPT in the child's environment, so one too long
    # for execve fails the exec of /bin/sh itself (E2BIG).
    my ( $got, $warned, $err ) = contained( $repo, sub {
        $f->_run_command( $repo, { max_runtime => 60 }, 'echo started', undef, undef,
            prompt => 'x' x $size );
    } );
    my ( $code, $out ) = @$got;
    my $log = $repo->child('.karr.log')->slurp_utf8;

    is $err, '', 'the run does not throw';
    isnt $code, 99, 'the child did not return out of _run_command';
    is $code, 126, 'a command that could not be executed exits 126';
    unlike $out // '', qr/started/, 'and it never ran';
    like $log, qr/START-FAILED exec \/bin\/sh: \S/, 'the board log says why'
        or diag "log was:\n$log";
    is scalar( grep { /cannot start the command in \Q$repo\E: exec \/bin\/sh: \S/ } @$warned ), 1,
        'and so does STDERR, once'
        or diag "warnings were:\n@$warned";
    unlike $log . join( '', @$warned ), qr/ at \S+ line \d+/, 'with no karr source location';
    is waitpid( -1, POSIX::WNOHANG() ), -1, 'no child of this process is left over';
};

subtest 'one tick: the failed board is booked as failed and the next board runs once' => sub {
    my $work   = tempdir( CLEANUP => 1 );
    my $name   = "k439-a-$$";
    my $failing = $work->child($name);
    my $later   = $work->child('b');
    my $marker = $work->child('marker');
    $_->mkpath for $failing, $later;

    # Plain directories, as in t/186: --force takes them into the run. The
    # first board is configured by a relative path, the one the child loses.
    $failing->child('.karr')->spew_utf8("mode: single\ncommand: echo ran-a >> '$marker.a'\n");
    $later->child('.karr')->spew_utf8("mode: single\ncommand: echo ran-b >> '$marker'\n");
    my $cfg = $work->child('config.yml');
    $cfg->spew_utf8("dirs:\n  - $name\n  - $later\n");

    my $f = App::karr::Foundation->new(
        config => "$cfg", force => 1, _stream_to_terminal => 0 );

    local $K402::T122::IN_CHILD = sub { chdir '/' };
    local @SIG{qw( TERM INT HUP )} = @SIG{qw( TERM INT HUP )};    # run() sets and resets them
    my ( $got, $warned, $err ) = contained( $work, sub { $f->run } );
    my $log = $failing->child('.karr.log')->exists ? $failing->child('.karr.log')->slurp_utf8 : '';

    is $err, '', 'the tick does not throw';
    is $got->[0], 0, 'and exits 0: it finished, as it does when any agent run fails';
    is_deeply [ $marker->exists ? $marker->lines_utf8 : () ], ["ran-b\n"],
        'the later board was run exactly once';
    ok !path("$marker.a")->exists, 'the command of the failed board never ran';
    is $f->_state_get( $failing, 'last_exit' ), 127, 'the failed board is booked with its exit code, not as a clean run';
    is $f->_state_get( $failing, 'last_error' ), 'exit=127', 'and as the common error any non-zero exit is';
    like $log, qr/START-FAILED chdir \Q$name\E: \S/, 'its log says why'
        or diag "log was:\n$log";
    is scalar( grep { /cannot start the command in \Q$name\E: chdir \Q$name\E: \S/ } @$warned ), 1,
        'and so does STDERR, once'
        or diag "warnings were:\n@$warned";
    is waitpid( -1, POSIX::WNOHANG() ), -1, 'no child of this process is left over';
};
}
}

done_testing;
