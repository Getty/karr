#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();

use Config;
use IO::Socket::INET ();
use POSIX ();
use Path::Tiny qw( path );
use Time::HiRes ();
use TestClosures qw( closures_kill_perl );
use TestDenied qw( new_scene run reset_log pushes origin_has_refs refs_dump );

# Ticket k421: a deletion that had landed on the remote when the push ran into
# KARR_TRANSPORT_TIMEOUT -- a post-receive hook that is still running -- was
# sent again, came back "stale info" because the ref was gone, and `karr delete`
# reported "task 1 changed on the remote while this command ran", took back what
# it could, asked to run the command again and exited 1. The remote holding what
# this push meant to put there counts as landed.
#
# The scene is the one on the card: the hook writes `slow`, then sleeps past the
# timeout, and only the first push that reaches it does. Both routes: the git
# CLI against a path, and the native transport, which runs no hook against a
# path, against a `git daemon` on a loopback port. Throwaway repositories only.
#
# The scene needs the push to have landed when the timeout struck, and a slow
# host may not manage that within two seconds (k540). The hook's marker says:
# post-receive runs after the refs are updated, and no timeout strikes before
# its limit has passed since karr was started, so a marker written within the
# limit of that start was there in time. A run that timed out without it is no
# verdict: it is tried again on a fresh board with a longer limit, and skipped
# with that reason when the longest was too short. Nothing else is retried --
# a run whose push never timed out goes to the assertions, and fails there.

my @TIMEOUTS = ( 2, 8, 24 );

my @DAEMONS;
END {
    local $?;
    for my $pid (@DAEMONS) { kill 'TERM', $pid; waitpid $pid, 0 }
}

# The port of a git daemon serving $work, or nothing.
sub start_daemon {
    my ($work) = @_;
    for ( 1 .. 5 ) {
        my $probe = IO::Socket::INET->new( LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1 )
            or return;
        my $port = $probe->sockport;
        close $probe;

        my $pid = fork;
        return unless defined $pid;
        unless ($pid) {
            open STDOUT, '>',  "$work/daemon.log";
            open STDERR, '>>', "$work/daemon.log";
            { exec( 'git', 'daemon', '--export-all', '--enable=receive-pack', '--reuseaddr',
                '--listen=127.0.0.1', "--port=$port", "--base-path=$work", $work ) }
            POSIX::_exit(1);
        }

        my $deadline = time + 120;
        while ( time < $deadline && waitpid( $pid, POSIX::WNOHANG() ) == 0 ) {
            if ( IO::Socket::INET->new( PeerAddr => '127.0.0.1', PeerPort => $port ) ) {
                push @DAEMONS, $pid;
                return $port;
            }
            Time::HiRes::sleep(0.1);
        }
        kill 'TERM', $pid;
        waitpid $pid, 0;
    }
    return;
}

sub slow_hook {
    my ( $s, $sleep ) = @_;
    my $hook = path("$s->{origin}/hooks/post-receive");
    $hook->spew_raw(<<"HOOK");
#!/bin/sh
cat >/dev/null
[ -e '$s->{work}/slow' ] && exit 0
echo slow >> '$s->{work}/slow'
sleep $sleep
HOOK
    chmod 0755, "$hook" or die "chmod $hook: $!";
    # While a hook runs, receive-pack sends a keepalive every 5 s, and the
    # native limit is per read: with one, no longer limit would ever strike.
    system( 'git', '-C', $s->{origin}, 'config', 'receive.keepAlive', '0' ) == 0
        or die 'git config receive.keepAlive';
    return;
}

# The activity log as a repository holds it.
sub log_in {
    my ($repo) = @_;
    return join '', map { scalar `git -C '$repo' show '$_:data'` }
        split /\n/, `git -C '$repo' for-each-ref --format='%(refname)' refs/karr/log`;
}

my $DELETED = qr/"action":"delete"/;

for my $native ( 0, 1 ) {
    my $route = $native ? 'native' : 'git CLI';

    subtest "$route: a deletion that landed before the push timed out is a deletion" => sub {
        plan skip_all => $TestClosures::NO_CLOSURES if $native && closures_kill_perl();
        plan skip_all => 'fork is not available on this platform'
            if $native && !$Config{d_fork};
        local $ENV{KARR_NO_CLI_FALLBACK};
        local $ENV{KARR_TRANSPORT_TIMEOUT};

        my ( $s, $r, $took, $pushes, $timeout );
        for my $limit (@TIMEOUTS) {
            $timeout = $limit;
            $ENV{KARR_NO_CLI_FALLBACK} = '';
            delete $ENV{KARR_TRANSPORT_TIMEOUT};
            $s = new_scene( seed => 2 );
            if ($native) {
                my $port = start_daemon( $s->{work} )
                    or plan skip_all => 'no git daemon on a loopback port here';
                system( 'git', '-C', $s->{clone}, 'config', 'remote.origin.url',
                    "git://127.0.0.1:$port/origin.git" ) == 0 or die 'git config';
            }
            $ENV{KARR_NO_CLI_FALLBACK} = $native ? 1 : '';
            slow_hook( $s, $timeout + 4 );
            die 'a deletion is in the log before the scene'
                if log_in( $s->{origin} ) =~ $DELETED;

            $ENV{KARR_TRANSPORT_TIMEOUT} = $timeout;
            reset_log($s);
            my $start = Time::HiRes::time();
            $r    = run( $s, 'delete', '1', '--yes' );
            $took = Time::HiRes::time() - $start;
            diag "stdout: $r->{stdout}\nstderr: $r->{stderr}\ntook: $took" if $ENV{KARR_TEST_DIAG};
            $pushes = pushes($s);

            # A tenth of a second for the file system's coarser clock.
            my $marked = ( Time::HiRes::stat("$s->{work}/slow") )[9];
            last if defined $marked && $marked - $start < $timeout - 0.1;
            last unless $r->{stderr} =~ /timed out/;

            my $why = "the push had not landed when the ${timeout}s timeout struck";
            plan skip_all => "$why, the longest limit tried: this host is too slow for the scene"
                if $timeout == $TIMEOUTS[-1];
            note "$why; trying a longer limit";
        }

        # The scene happened: the hook ran, and karr did not wait it out.
        ok -e "$s->{work}/slow", 'the remote ran its post-receive hook';
        cmp_ok $took, '>=', $timeout, 'the push waited out the limit';
        if ($native) {
            is $pushes, 0, 'no git push command: the native route';
            like $r->{stderr}, qr/git push failed: .*timed out/,
                'and its first push ran into the limit';
        }
        else {
            cmp_ok $pushes, '>=', 1, 'git push commands: the CLI route';
            like $r->{stderr}, qr/git push timed out after ${timeout}s/,
                'and the first was stopped at the limit';
        }

        is $r->{exit}, 0, 'exit 0';
        like $r->{stdout}, qr/^Deleted task 1\b/m, '"Deleted task 1"';
        unlike $r->{stdout}, qr/may or may not|not on the remote/, 'with no reservation';
        unlike $r->{stderr}, qr/Run the command again/, 'nothing asks to run it again';
        unlike $r->{stderr}, qr/changed on the remote|taken back/,
            'nothing was read as a lost race or taken back';

        for my $side (qw( origin clone )) {
            ok !origin_has_refs( $s->{$side}, 'refs/karr/tasks/1' ), "$side: card 1 is gone";
            ok origin_has_refs( $s->{$side}, 'refs/karr/tasks/2' ),  "$side: card 2 is there";
            like log_in( $s->{$side} ), $DELETED, "$side: the log holds the deletion";
        }

        # A second look: nothing comes back.
        my $board = refs_dump( $s->{origin} );
        my $sync  = run( $s, 'sync' );
        is $sync->{exit}, 0, 'karr sync: exit 0';
        is refs_dump( $s->{origin} ), $board, 'and changes nothing on the remote';
        ok !origin_has_refs( $s->{origin}, 'refs/karr/tasks/1' ), 'card 1 stays gone on the remote';
        ok !origin_has_refs( $s->{clone},  'refs/karr/tasks/1' ), 'and in the clone';
        my $list = run( $s, 'list' );
        unlike $list->{stdout}, qr/seed 1/, 'karr list does not show it';
        unlike $list->{stderr}, qr/not (?:be )?on the remote/, 'and warns of nothing unpublished';
    };
}

done_testing;
