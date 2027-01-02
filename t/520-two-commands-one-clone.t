#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use Config;
# The scenes hold a karr process at a point of its pull through two
# descriptors it inherits (t/lib/StepGate.pm), which needs a real fork.
BEGIN {
    plan skip_all => 'fork is not available on this platform' unless $Config{d_fork};
}
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr qw( run_karr run_karr_subproc );
require_git_c();

use File::Spec;
use File::Temp qw( tempdir );
use Fcntl qw( F_GETFD F_SETFD FD_CLOEXEC );
use POSIX ();

# Ticket k520, found with k515: two commands of one clone share everything a
# pull and a push work on -- the board, the mirror of the remote
# (refs/karr-remote/*) and what the last fetch found
# (refs/karr-local/fetched/*) -- and nothing holds across fetch, reconcile,
# write and push. So one command decides with what the other wrote meanwhile:
#
#   command B fetches;
#   command A pulls, writes and pushes, and the mirror follows its push;
#   B reconciles with its fetch from before A's push.
#
# What A published is in the mirror and on the board but not in B's fetch,
# which reads as "the remote took it back", and B takes it back in the clone:
# a created card is gone, an edit undone, a deleted card back. Both commands
# end with exit 0 and say nothing. The remote keeps A's write and the next
# pull brings it again; until then the clone shows a board that is neither
# what A wrote nor what B saw. With two clones instead of two commands of one,
# nothing of this happens.
#
# Whether a lock for the clone or a second fetch closes this is not decided,
# so the three scenes assert what should hold as TODO. Their other assertions
# are plain: they show that the stepping took place as described. With a lock,
# A cannot run while B is held, and the scenes are written anew with the fix.
#
# The stepping has no clock in it. B announces the point it stopped at on a
# pipe and waits on another; A runs from start to end in between; every wait
# is a blocking read or a waitpid.

my $ROOT = Cwd::abs_path('.');
my $BIN  = "$ROOT/bin/karr";
my $TODO_K520 = 'k520: two commands in one clone, lock or re-fetch not decided';

sub _scene {
    my $work = tempdir( 'k520-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    system( 'git', 'init', '-q', '--bare', "$work/origin.git" ) == 0
        or die "cannot create origin";
    for my $name (qw( a b )) {
        system("git clone -q '$work/origin.git' '$work/$name' 2>/dev/null") == 0
            or die "cannot clone $name";
        system( 'git', '-C', "$work/$name", 'config', 'user.email', 'dev@karr.test' ) == 0 or die;
        system( 'git', '-C', "$work/$name", 'config', 'user.name',  'Dev' ) == 0 or die;
    }
    for my $setup (
        [ 'a', 'init',   '--name', 'K520' ],
        [ 'a', 'create', 'seed one',   '--status', 'todo' ],
        [ 'a', 'create', 'seed two',   '--status', 'todo', '--body', 'as seeded' ],
        [ 'a', 'create', 'seed three', '--status', 'todo' ],
        [ 'b', 'sync' ],
    ) {
        my ( $clone, @argv ) = @$setup;
        my $r = run_karr( '.', '--dir', "$work/$clone", @argv );
        die "setup 'karr @argv' failed: $r->{stdout}$r->{stderr}" if $r->{exit};
    }
    return $work;
}

sub _slurp {
    my ($file) = @_;
    open my $fh, '<', $file or return '';
    local $/;
    my $text = <$fh>;
    return defined $text ? $text : '';
}

# Starts bin/karr with StepGate and returns once it stands at $point.
sub _start_held_at {
    my ( $point, $work, $env, $dir, @argv ) = @_;
    my ( $at_r, $at_w, $go_r, $go_w );
    {
        # The two ends the child uses stay open across its exec.
        local $^F = 1023;
        pipe( $at_r, $at_w ) or die "pipe: $!";
        pipe( $go_r, $go_w ) or die "pipe: $!";
    }
    my $pid = fork // die "fork: $!";
    unless ($pid) {
        close $at_r;
        close $go_w;
        %ENV = (
            %ENV, %$env,
            KARR_TEST_GATES   => $point,
            KARR_TEST_GATE_AT => fileno($at_w),
            KARR_TEST_GATE_GO => fileno($go_r),
        );
        open STDIN,  '<', File::Spec->devnull or POSIX::_exit(126);
        open STDOUT, '>', "$work/held.out"    or POSIX::_exit(126);
        open STDERR, '>', "$work/held.err"    or POSIX::_exit(126);
        exec( $^X, "-I$ROOT/lib", "-I$ROOT/t/lib", '-MTestSandbox', '-MStepGate',
            $BIN, '--dir', $dir, @argv )
            or POSIX::_exit(127);
    }
    close $at_w;
    close $go_r;
    # Ours alone: a process started while the other is held must not keep them
    # open.
    fcntl( $_, F_SETFD, fcntl( $_, F_GETFD, 0 ) | FD_CLOEXEC ) for $at_r, $go_w;

    my $held = { pid => $pid, work => $work, go => $go_w };
    my $at = readline $at_r;    # the point, or the end of the file: it ended
    close $at_r;
    return $held if defined $at && $at eq "$point\n";
    _finish($held);
    die "the held command ended before it got to $point\n"
      . "stdout: $held->{stdout}\nstderr: $held->{stderr}\n";
}

# Lets the held command go on and waits for its end.
sub _finish {
    my ($held) = @_;
    # A command that ended on its own left no reader behind: without this the
    # write would end the test by SIGPIPE, and what it has to say would be lost.
    local $SIG{PIPE} = 'IGNORE';
    print { $held->{go} } "go\n";
    close $held->{go};
    waitpid $held->{pid}, 0;
    $held->{exit}   = $? >> 8;
    $held->{stdout} = _slurp("$held->{work}/held.out");
    $held->{stderr} = _slurp("$held->{work}/held.err");
    return $held;
}

# B -- a move of card 1 in $b_dir, under another role, so that the two
# commands do not share an activity log ref -- is held right after its fetch;
# A runs in clone a from its pull to the end of its push; then B goes on.
# Returns both.
sub _a_inside_b {
    my ( $work, $b_dir, @a_argv ) = @_;
    my $b = _start_held_at( 'fetched', $work, { KARR_ROLE => 'agent' }, $b_dir,
        'move', '1', 'in-progress', '--claim', 'bob' );
    my $a = run_karr_subproc( '.', '--dir', "$work/a", @a_argv );
    _finish($b);
    return ( $a, $b );
}

sub _has_ref {
    my ( $dir, $ref ) = @_;
    my $oid = `git -C '$dir' rev-parse -q --verify '$ref' 2>/dev/null`;
    return $oid =~ /\A[0-9a-f]{40}/ ? 1 : 0;
}

sub _card {
    my ( $dir, $id ) = @_;
    my $text = `git -C '$dir' show 'refs/karr/tasks/$id/data:data' 2>/dev/null`;
    return defined $text ? $text : '';
}

# Every line of every activity log in $dir.
sub _log {
    my ($dir) = @_;
    my @refs = map { /(\S+)\s*\z/ ? $1 : () }
        `git -C '$dir' for-each-ref --format='%(refname)' refs/karr/log/`;
    return join '', map { scalar `git -C '$dir' show '$_:data' 2>/dev/null` } @refs;
}

sub _said {
    my ($r) = @_;
    return "stdout: $r->{stdout}\nstderr: $r->{stderr}";
}

subtest 'a card created while another command of the clone holds an older fetch' => sub {
    my $work = _scene();
    my ( $a, $b ) = _a_inside_b( $work, "$work/a",
        'create', 'made meanwhile', '--status', 'todo' );

    is( $a->{exit}, 0, 'create succeeds' ) or diag _said($a);
    is( $b->{exit}, 0, 'the move beside it succeeds' ) or diag _said($b);
    my ($id) = $a->{stdout} =~ /^Created task (\d+): made meanwhile$/m;
    ok( defined $id, 'create says which card it created' ) or diag _said($a);
    $id //= 4;
    ok( _has_ref( "$work/origin.git", "refs/karr/tasks/$id/data" ),
        "card $id is on the remote" );
    like( _card( "$work/a", 1 ), qr/^status: in-progress$/m, 'the move is in the clone' );

    TODO: {
        local $TODO = $TODO_K520;
        ok( _has_ref( "$work/a", "refs/karr/tasks/$id/data" ),
            "card $id is in the clone it was created in" );
        like( _log("$work/a"), qr/"action":"create"[^\n]*"task_id":$id\b/,
            'and the log of the clone says so' );
    }
};

subtest 'an edit made while another command of the clone holds an older fetch' => sub {
    my $work = _scene();
    my ( $a, $b ) = _a_inside_b( $work, "$work/a",
        'edit', '2', '--body', 'changed meanwhile' );

    is( $a->{exit}, 0, 'edit succeeds' ) or diag _said($a);
    is( $b->{exit}, 0, 'the move beside it succeeds' ) or diag _said($b);
    like( _card( "$work/origin.git", 2 ), qr/changed meanwhile/,
        'the edit is on the remote' );

    TODO: {
        local $TODO = $TODO_K520;
        like( _card( "$work/a", 2 ), qr/changed meanwhile/,
            'the edit is in the clone it was made in' );
    }
};

subtest 'a delete made while another command of the clone holds an older fetch' => sub {
    my $work = _scene();
    my ( $a, $b ) = _a_inside_b( $work, "$work/a", 'delete', '3', '--yes' );

    is( $a->{exit}, 0, 'delete succeeds' ) or diag _said($a);
    is( $b->{exit}, 0, 'the move beside it succeeds' ) or diag _said($b);
    ok( !_has_ref( "$work/origin.git", 'refs/karr/tasks/3/data' ),
        'card 3 is gone from the remote' );

    TODO: {
        local $TODO = $TODO_K520;
        ok( !_has_ref( "$work/a", 'refs/karr/tasks/3/data' ),
            'card 3 is gone from the clone it was deleted in' );
    }
};

subtest 'the same two commands in two clones lose nothing' => sub {
    my $work = _scene();
    my ( $a, $b ) = _a_inside_b( $work, "$work/b",
        'create', 'made meanwhile', '--status', 'todo' );

    is( $a->{exit}, 0, 'create succeeds' ) or diag _said($a);
    is( $b->{exit}, 0, 'the move in the other clone succeeds' ) or diag _said($b);
    my ($id) = $a->{stdout} =~ /^Created task (\d+): made meanwhile$/m;
    ok( defined $id, 'create says which card it created' ) or diag _said($a);
    $id //= 4;
    ok( _has_ref( "$work/a", "refs/karr/tasks/$id/data" ),
        "card $id is in the clone it was created in" );
    ok( _has_ref( "$work/origin.git", "refs/karr/tasks/$id/data" ),
        'and on the remote' );
    like( _log("$work/a"), qr/"action":"create"[^\n]*"task_id":$id\b/,
        'and the log of that clone says so' );
    like( _card( "$work/origin.git", 1 ), qr/^status: in-progress$/m,
        'the move is on the remote' );
};

done_testing;
