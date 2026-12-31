#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
use TestKarr qw( run_karr );
require_git_c();

BEGIN {
    plan skip_all => 'no SIGPIPE on MSWin32' if $^O eq 'MSWin32';
}

use File::Temp qw( tempdir );
use IO::Socket::INET;
use Path::Tiny qw( path );
use POSIX ();
use Socket qw( SOL_SOCKET SO_LINGER );
use TestClosures qw( require_native_transport );
use App::karr::Git;
use Git::Native::Remote;

# Ticket k409: libgit2 writes to its sockets without MSG_NOSIGNAL, so a git://
# remote that closed the connection early killed karr with SIGPIPE: no message,
# and no exit code from the contract (ADR 0002). Now the write fails and karr
# reports it. What must not change with it: a child process still starts with
# SIGPIPE at its default, and a closed STDOUT still ends karr.

require_native_transport();

# A harness that ignores SIGPIPE itself would hide all of it.
$SIG{PIPE} = 'DEFAULT';

my $BIN = Cwd::abs_path('bin/karr');
my $LIB = Cwd::abs_path('lib');

my @KIDS;
END {
    local $?;
    for my $pid (@KIDS) { kill 'TERM', $pid; waitpid $pid, 0 }
}

# A git:// remote that advertises one ref, with an object nobody has, and then
# closes the connection: every later packet of the client meets a dead socket.
# $how 'reset' closes it hard, so that already the first one does.
sub closing_remote {
    my ( $ref, $how ) = @_;
    my $listen = IO::Socket::INET->new( Listen => 5, LocalAddr => '127.0.0.1' )
        or plan skip_all => "no loopback socket here: $!";
    my $pid    = fork // die "fork: $!";
    if ( !$pid ) {
        local $SIG{TERM} = 'DEFAULT';
        local $SIG{PIPE} = 'IGNORE';
        alarm 300;    # should the test be killed without its END block
        while ( my $c = $listen->accept ) {
            sysread $c, my $len, 4;
            sysread $c, my $request, hex($len) - 4;
            my $line = ( '1' x 40 ) . " $ref\0report-status delete-refs ofs-delta\n";
            syswrite $c, sprintf( '%04x', 4 + length $line ) . $line . '0000';
            setsockopt $c, SOL_SOCKET, SO_LINGER, pack( 'ii', 1, 0 ) if $how eq 'reset';
            close $c;
        }
        POSIX::_exit(0);
    }
    push @KIDS, $pid;
    return 'git://127.0.0.1:' . $listen->sockport . '/origin.git';
}

sub repo {
    my $dir = tempdir( CLEANUP => 1 );
    system 'git', 'init', '-q', $dir;
    system 'git', '-C', $dir, 'config', 'user.email', 'a@karr.test';
    system 'git', '-C', $dir, 'config', 'user.name',  'agent-a';
    return $dir;
}

# bin/karr as a process of its own, with its raw wait status: the exit code and
# the signal it died from are what this file is about. $stdout is the handle it
# prints to; without it both streams go to one file.
sub karr {
    my ( $dir, $stdout, @argv ) = @_;
    my $file = Path::Tiny->tempfile;
    my $pid  = fork // die "fork: $!";
    if ( !$pid ) {
        open STDERR, '>', "$file";
        open STDOUT, '>&', $stdout // \*STDERR;
        exec $^X, "-I$LIB", $BIN, '--dir', $dir, @argv or POSIX::_exit(127);
    }
    waitpid $pid, 0;
    return { exit => $? >> 8, signal => $? & 127, out => $file->slurp_utf8 };
}

my $board = repo();
is run_karr( $board, 'init' )->{exit}, 0, 'a board';
is run_karr( $board, 'create', 'One' )->{exit}, 0, 'with a card';
is run_karr( $board, qw( set-refs refs/helper/x hello ) )->{exit}, 0, 'and a helper ref';
system 'git', '-C', $board, 'remote', 'add', 'origin', 'nowhere';
my $empty = repo();
system 'git', '-C', $empty, 'remote', 'add', 'origin', 'nowhere';

my $BOARD_REF = 'refs/karr/meta/board-id';
my %RESET = map { $_ => 1 } 'the board fetch', 'the board push', 'a helper ref fetch';
for my $how (qw( close reset )) {
    for my $case (
        [ 'the board fetch', $board, $BOARD_REF, [qw( sync --pull )],
            qr/^\s+\S.*\n(?:.*\n)*^Pull failed after 3 attempts/m ],
        [ 'the board push', $board, 'refs/heads/x', [qw( sync --push )],
            qr/^\s+\S.*\n(?:.*\n)*^Push failed after 3 attempts/m ],
        [ 'the fetch in front of a write', $board, $BOARD_REF, [qw( create Two )],
            qr/^Pull failed after 3 attempts/m ],
        [ 'a helper ref fetch', $board, 'refs/helper/x', [qw( get-refs refs/helper/x )],
            qr{^Failed to fetch refs/helper/x}m ],
        [ 'a helper ref push', $board, 'refs/heads/x', [qw( set-refs refs/helper/x again )],
            qr{refs/helper/x}m ],
        [ 'the probe for a board', $empty, $BOARD_REF, ['list'],
            qr/^karr: could not fetch the board from the remote: \S/m ],
    ) {
        my ( $what, $dir, $ref, $argv, $says ) = @$case;
        next if $how eq 'reset' && !$RESET{$what};
        subtest "$what, connection $how" => sub {
            system 'git', '-C', $dir, 'remote', 'set-url', 'origin',
                closing_remote( $ref, $how );
            local $ENV{KARR_NO_CLI_FALLBACK} = 1;
            my $r = karr( $dir, undef, @$argv );
            is $r->{signal}, 0, 'karr is not killed by a signal';
            is $r->{exit}, 1, 'it exits 1';
            like $r->{out}, $says, 'and says what failed';
            diag $r->{out} if $ENV{KARR_TEST_DIAG};
        };
    }
}

subtest 'the CLI fallback still gets its turn' => sub {
    system 'git', '-C', $board, 'remote', 'set-url', 'origin',
        closing_remote( $BOARD_REF, 'close' );
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $r = karr( $board, undef, qw( sync --pull ) );
    is $r->{signal}, 0, 'karr is not killed by a signal';
    is $r->{exit}, 1, 'it exits 1';
    like $r->{out}, qr/git fetch \(CLI fallback\) failed/, 'and git had been asked too';
};

# What SIGPIPE is set to in a process started from here.
sub childs_sigpipe {
    my $out = qx{"$^X" -e 'print \$SIG{PIPE} // "DEFAULT"'};
    return $out || 'DEFAULT';
}

subtest 'a child process does not inherit an ignored SIGPIPE' => sub {
    {
        local $SIG{PIPE} = 'IGNORE';
        is childs_sigpipe(), 'IGNORE', 'an ignored one would be seen';
    }
    my $git = App::karr::Git->new( dir => $board );
    my %during;
    no warnings 'redefine';
    for my $call (qw( fetch push list_refs )) {
        no strict 'refs';
        local *{"Git::Native::Remote::$call"} =
            sub { $during{$call} = childs_sigpipe(); die "stop here\n" };
        local $ENV{KARR_NO_CLI_FALLBACK} = 1;
        $call eq 'fetch'     ? $git->pull
            : $call eq 'push' ? $git->push_ref('refs/helper/x')
            :                   $git->remote_has_board;
        is $during{$call}, 'DEFAULT', "not during a native $call";
        is childs_sigpipe(), 'DEFAULT', 'nor after it';
    }

    local $SIG{PIPE} = 'IGNORE';
    ok !$git->pull, 'a failed pull';
    is $SIG{PIPE}, 'IGNORE', "leaves the caller's own setting in place";
};

subtest 'a closed STDOUT still ends karr' => sub {
    my $clone  = repo();
    my $origin = tempdir( CLEANUP => 1 );
    system 'git', 'init', '-q', '--bare', $origin;
    system 'git', '-C', $clone, 'remote', 'add', 'origin', $origin;
    is run_karr( $clone, 'init' )->{exit}, 0, 'a board';

    pipe my $reader, my $writer or die "pipe: $!";
    close $reader;
    local $ENV{KARR_NO_CLI_FALLBACK} = 1;
    for my $argv ( ['list'], [ 'sync', '--pull' ] ) {
        my $r = karr( $clone, $writer, @$argv );
        is $r->{signal}, POSIX::SIGPIPE(), "karr @$argv is ended by SIGPIPE, as before";
    }
};

done_testing;
