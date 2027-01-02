#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c git_at_least );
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
use TestDenied qw( new_scene run refs_dump no_atomic );
use App::karr::Git;

# Ticket k416: a guarded push can land on the remote and lose the reply -- the
# connection drops after the refs are written, or the answer takes longer than
# the transport timeout. The clone then knows nothing of what it published, and
# the next attempt finds the remote at the value it is sending instead of the
# one it expected.
#
# git's --force-with-lease calls that ref up to date. The native lease had no
# such case and called it stale, so `karr create` took its card back and ran
# again, once per attempt: three cards on the remote and exit 1. `karr pick`
# claimed two cards and said there was none to pick.
#
# Both routes are held to the same answers here: what the remote already holds
# at the value being sent has landed, and only a third value is a lost race.
#
# Ticket k486: the same for a deletion. A ref this push deletes and the remote
# no longer has is there as sent; git answers "stale info" for it as for a
# third value, so karr has to tell the two apart itself.

my $CARD1 = 'refs/karr/tasks/1/data';
my $CARD2 = 'refs/karr/tasks/2/data';

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

sub oid {
    my ( $dir, $ref ) = @_;
    my $oid = `git -C '$dir' rev-parse -q --verify '$ref' 2>/dev/null`;
    chomp $oid;
    return length $oid ? $oid : undef;
}

sub mirror { return $_[0] =~ s{\Arefs/karr/}{refs/karr-remote/origin/}r }

# What a push that landed and lost its reply leaves behind: the refs on the
# origin as this clone holds them (gone there, when it deleted them), and
# nothing in the clone that says so.
sub land_unseen {
    my ( $s, @refs ) = @_;
    my @specs = map { defined oid( $s->{clone}, $_ ) ? "+$_:$_" : ":$_" } @refs;
    system( 'git', '-C', $s->{clone}, 'push', '-q', 'origin', @specs ) == 0
        or die 'git push behind the back of karr';
    return;
}

# Another clone's version of a ref on the origin: neither what this clone last
# saw there nor what it is about to send.
sub third_value {
    my ( $s, $ref ) = @_;
    my $was = oid( $s->{origin}, $ref );
    my $now = `git -C '$s->{origin}' -c user.name=p -c user.email=p\@karr.test commit-tree -m other '$was^{tree}'`;
    chomp $now;
    system( 'git', '-C', $s->{origin}, 'update-ref', $ref, $now ) == 0
        or die 'git update-ref on the origin';
    return $now;
}

sub edit_here {
    my ( $s, @refs ) = @_;
    my $git = git_at( $s->{clone} );
    $git->write_ref( $_, "the version of this clone\n" ) or die "write $_" for @refs;
    return $git;
}

# A counting pre-push hook in the clone: every run appends a line.
sub counting_hook {
    my ($s) = @_;
    my $runs = path("$s->{work}/pre-push.runs");
    my $hook = path("$s->{clone}/.git/hooks/pre-push");
    $hook->parent->mkpath;
    $hook->spew_raw("#!/bin/sh\necho run >> '$runs'\n");
    chmod 0755, "$hook";
    return $runs;
}

sub delete_here {
    my ( $s, @refs ) = @_;
    my $git = git_at( $s->{clone} );
    $git->delete_ref($_) or die "delete $_" for @refs;
    return $git;
}

for my $native ( 0, 1 ) {
    my $route = $native ? 'native' : 'git CLI';
    my $scene = sub {
        plan skip_all => $TestClosures::NO_CLOSURES if $native && closures_kill_perl();
        $ENV{KARR_NO_CLI_FALLBACK} = $native ? 1 : '';
        return new_scene( seed => 2 );
    };

    subtest "$route: a ref the remote already holds as sent has landed" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s   = $scene->();
        my $git = edit_here( $s, $CARD1 );
        land_unseen( $s, $CARD1 );

        ok $git->push, 'the push succeeds' or diag $git->last_error;
        is_deeply $git->push_stale, [], 'nothing is stale';
        is $git->push_failure, undef, 'and no failure is recorded';
        is oid( $s->{clone}, mirror($CARD1) ), oid( $s->{clone}, $CARD1 ),
            'the mirror holds the card as sent';
        is_deeply $git->unpublished_refs, {}, 'nothing is left to publish';
        ok !$git->push_updated($CARD1), 'it is not an update this push made';
    };

    subtest "$route: beside a ref that still has to go" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s   = $scene->();
        my $git = edit_here( $s, $CARD1, $CARD2 );
        land_unseen( $s, $CARD1 );

        ok $git->push, 'the push succeeds' or diag $git->last_error;
        is_deeply $git->push_stale, [], 'nothing is stale';
        is oid( $s->{origin}, $CARD2 ), oid( $s->{clone}, $CARD2 ), 'the other card is sent';
        ok $git->push_updated($CARD2),  'as an update of this push';
        ok !$git->push_updated($CARD1), 'the card already there is none';
        is_deeply $git->unpublished_refs, {}, 'nothing is left to publish';
    };

    subtest "$route: a deletion the remote already has has landed" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s    = $scene->();
        my $git  = delete_here( $s, $CARD1 );
        my $runs = counting_hook($s);
        land_unseen( $s, $CARD1 );
        $runs->remove;
        is oid( $s->{origin}, $CARD1 ), undef, 'the card is gone on the origin (precondition)';

        ok $git->push, 'the push succeeds' or diag $git->last_error;
        is_deeply $git->push_stale, [], 'nothing is stale';
        is $git->push_failure, undef, 'and no failure is recorded';
        ok !$git->push_updated($CARD1), 'it is not an update this push made';
        is oid( $s->{clone}, mirror($CARD1) ), undef, 'the mirror drops the card';
        is_deeply $git->unpublished_refs, {}, 'nothing is left to publish';
        ok !$git->has_pending_deletes, 'the tombstone is cleared';
        is $runs->exists ? scalar( () = $runs->lines ) : 0, $native ? 0 : 1,
            'the pre-push hook runs for the push, not for the question about the ref';
    };

    subtest "$route: a deletion the remote holds at the expected value is sent" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s   = $scene->();
        my $git = delete_here( $s, $CARD1 );

        ok $git->push, 'the push succeeds' or diag $git->last_error;
        is oid( $s->{origin}, $CARD1 ), undef, 'the card is deleted on the origin';
        ok $git->push_updated($CARD1), 'by this push';
        is_deeply $git->unpublished_refs, {}, 'nothing is left to publish';
    };

    subtest "$route: a deletion of a ref at a third value is a lost race" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s     = $scene->();
        my $git   = delete_here( $s, $CARD1 );
        my $other = third_value( $s, $CARD1 );

        ok !$git->push, 'the push fails';
        is_deeply $git->push_stale, [$CARD1], 'the deletion is stale';
        is oid( $s->{origin}, $CARD1 ), $other, "the remote keeps the other clone's version";
        is_deeply $git->unpublished_refs, { $CARD1 => 'deleted' },
            'and the deletion stays with this clone until a pull settles it';
    };

    subtest "$route: a deletion already there, beside a ref that still has to go" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s   = $scene->();
        delete_here( $s, $CARD1 );
        my $git = edit_here( $s, $CARD2 );
        land_unseen( $s, $CARD1 );

        ok $git->push, 'the push succeeds' or diag $git->last_error;
        is_deeply $git->push_stale, [], 'nothing is stale';
        is oid( $s->{origin}, $CARD2 ), oid( $s->{clone}, $CARD2 ), 'the other card is sent';
        ok $git->push_updated($CARD2),  'as an update of this push';
        ok !$git->push_updated($CARD1), 'the deletion already there is none';
        is_deeply $git->unpublished_refs, {}, 'nothing is left to publish';
    };

    subtest "$route: a deletion already there, beside a lost race" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s   = $scene->();
        delete_here( $s, $CARD1 );
        my $git = edit_here( $s, $CARD2 );
        land_unseen( $s, $CARD1 );
        my $other = third_value( $s, $CARD2 );

        ok !$git->push, 'the push fails';
        is_deeply $git->push_stale, [$CARD2], 'only the card that lost the race is stale';
        is oid( $s->{origin}, $CARD2 ), $other, "the remote keeps the other clone's version of it";
        is_deeply $git->unpublished_refs, { $CARD2 => 'changed' },
            'the deletion counts as landed';
    };

    subtest "$route: a third value on the remote is a lost race" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s     = $scene->();
        my $git   = edit_here( $s, $CARD1 );
        my $other = third_value( $s, $CARD1 );

        ok !$git->push, 'the push fails';
        is_deeply $git->push_stale, [$CARD1], 'the card is stale';
        is +( $git->push_failure || {} )->{class}, 'stale', 'push_failure says stale';
        is oid( $s->{origin}, $CARD1 ), $other, "the remote keeps the other clone's version";
        isnt oid( $s->{clone}, mirror($CARD1) ), oid( $s->{clone}, $CARD1 ),
            'the mirror does not claim the card';
    };

    subtest "$route: up to date beside a lost race" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s   = $scene->();
        my $git = edit_here( $s, $CARD1, $CARD2 );
        land_unseen( $s, $CARD1 );
        my $other = third_value( $s, $CARD2 );

        ok !$git->push, 'the push fails';
        is_deeply $git->push_stale, [$CARD2], 'only the card that lost the race is stale';
        is oid( $s->{origin}, $CARD2 ), $other, "the remote keeps the other clone's version of it";
        is oid( $s->{clone}, mirror($CARD1) ), oid( $s->{clone}, $CARD1 ),
            'the card already there counts as landed: the mirror holds it';
    };

    subtest "$route: the fleet push reads it the same way" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s    = $scene->();
        my $git  = git_at( $s->{clone} );
        my $step = 'refs/karr-foundation/chain/step/1';
        $git->write_ref( $step, "claimed\n" ) or die 'write the fleet ref';
        land_unseen( $s, $step );

        ok $git->push_foundation, 'the push succeeds' or diag $git->last_error;
        is_deeply $git->push_stale, [], 'nothing is stale';
        ok !$git->push_updated($step), 'it is not an update this push made';
        is_deeply $git->unpublished_refs, {}, 'nothing is left to publish';
    };
}

# A server without atomic pushes gets the CLI's push ref by ref.
for my $other ( 0, 1 ) {
    subtest 'git CLI, no atomic pushes: a deletion already there'
        . ( $other ? ', beside a lost race' : '' ) => sub {
        local $ENV{KARR_NO_CLI_FALLBACK} = '';
        my $s = new_scene( seed => 2 );
        no_atomic($s);
        delete_here( $s, $CARD1 );
        my $git = edit_here( $s, $CARD2 );
        land_unseen( $s, $CARD1 );
        third_value( $s, $CARD2 ) if $other;

        is !!$git->push, !$other, $other ? 'the push fails' : 'the push succeeds';
        is_deeply $git->push_stale, [ $other ? $CARD2 : () ], 'stale: the lost race alone';
        is_deeply $git->unpublished_refs, { $other ? ( $CARD2 => 'changed' ) : () },
            'the deletion counts as landed';
    };
}

# ---------------------------------------------------------------------------
# End to end, over a real receive-pack: `git daemon` on a loopback port, and a
# reference-transaction hook on the origin that kills receive-pack once a card
# is committed. The card is on the remote and the connection ends without an
# answer -- with no timeout to wait for, so a loaded host changes nothing.
#
# The hook stays in place for the whole command: a card written a second time
# would lose its reply a second time, and the count of its runs says how often
# a card was committed.
# ---------------------------------------------------------------------------

my @DAEMONS;
END {
    local $?;
    for my $pid (@DAEMONS) { kill 'TERM', $pid; waitpid $pid, 0 }
}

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

        # Until it listens, however long this host takes, or until it has
        # given up: another process had the port by then.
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

sub lose_the_reply_for_a_card {
    my ($s) = @_;
    my $hook = path("$s->{origin}/hooks/reference-transaction");
    $hook->spew_raw(<<"HOOK");
#!/bin/sh
[ "\$1" = committed ] || exit 0
grep -q ' refs/karr/tasks/' || exit 0
echo lost >> '$s->{work}/lost'
kill -KILL "\$PPID"
HOOK
    chmod 0755, "$hook" or die "chmod $hook: $!";
    return;
}

sub replies_lost {
    my ($s) = @_;
    my $lost = path("$s->{work}/lost");
    return $lost->exists ? scalar $lost->lines : 0;
}

# [ "id title status claimed_by" ] of every card in a repository.
sub cards {
    my ($dir) = @_;
    my $git = git_at($dir);
    return [ map {
        my $task = $git->load_task_ref($_);
        join ' ', $_, $task->title, $task->status, $task->claimed_by // '-';
    } sort { $a <=> $b } map { m{\Arefs/karr/tasks/(\d+)/data\z} ? $1 : () }
        $git->list_refs('refs/karr/tasks/') ];
}

sub daemon_scene {
    my (%opt) = @_;
    plan skip_all => 'fork is not available on this platform' unless $Config{d_fork};
    plan skip_all => 'git daemon does not accept pushes on MSWin32' if $^O eq 'MSWin32';
    plan skip_all => $TestClosures::NO_CLOSURES if closures_kill_perl();
    plan skip_all => 'the reference-transaction hook needs git 2.28'
        unless git_at_least( 2, 28 );

    $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s    = new_scene();
    my $port = start_daemon( $s->{work} );
    plan skip_all => 'no git daemon on a loopback port here' unless $port;
    system( 'git', '-C', $s->{clone}, 'config', 'remote.origin.url',
        "git://127.0.0.1:$port/origin.git" ) == 0 or die 'git config remote.origin.url';
    $ENV{KARR_NO_CLI_FALLBACK} = $opt{cli} ? '' : 1;
    return $s;
}

sub settled {
    my ($s) = @_;
    my $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'the next karr sync succeeds' or diag $r->{stderr};
    is refs_dump( $s->{origin}, 'refs/karr' ), refs_dump( $s->{clone}, 'refs/karr' ),
        'the origin and the clone hold the same board';
    return;
}

subtest 'native, a real receive-pack: karr create whose reply is lost creates one card' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = daemon_scene();
    lose_the_reply_for_a_card($s);

    my $r = run( $s, 'create', 'Dup' );
    diag "stdout: $r->{stdout}\nstderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is replies_lost($s), 1, 'the card was committed on the origin once, and the reply to it lost';
    is $r->{exit}, 0, 'karr create exits 0' or diag $r->{stderr};
    like $r->{stdout}, qr/^Created task 1\b/m, 'having created task 1';
    unlike $r->{stderr}, qr/changed on the remote while this command ran/,
        'it does not read its own card as a lost race';
    is_deeply cards( $s->{origin} ), ['1 Dup backlog -'], 'the origin holds the one card';
    settled($s);
};

subtest 'native, a real receive-pack: karr pick whose reply is lost claims one card' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = daemon_scene();
    for my $title (qw( One Two )) {
        is run( $s, 'create', $title, '--status', 'todo' )->{exit}, 0,
            "card $title is in todo (precondition)";
    }
    lose_the_reply_for_a_card($s);

    my $r = run( $s, 'pick', '--claim', 'agent-x', '--move', 'in-progress' );
    diag "stdout: $r->{stdout}\nstderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is replies_lost($s), 1, 'the claim was committed on the origin once, and the reply to it lost';
    is $r->{exit}, 0, 'karr pick exits 0' or diag $r->{stderr};
    unlike $r->{stdout} . $r->{stderr}, qr/No available tasks to pick/,
        'it does not say there was nothing to pick';
    unlike $r->{stderr}, qr/changed on the remote while this command ran/,
        'nor read its own claim as a lost race';
    is_deeply cards( $s->{origin} ), [ '1 One in-progress agent-x', '2 Two todo -' ],
        'the origin holds the one claim';
    settled($s);
};

for my $cli ( 0, 1 ) {
    my $route = $cli ? 'git CLI' : 'native';
    subtest "$route, a real receive-pack: karr delete whose reply is lost deletes the card" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s = daemon_scene( cli => $cli );
        is run( $s, qw( create One ) )->{exit}, 0, 'card 1 (precondition)';
        lose_the_reply_for_a_card($s);

        my $r = run( $s, qw( delete 1 --yes ) );
        diag "stdout: $r->{stdout}\nstderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        is replies_lost($s), 1, 'the deletion was committed on the origin once, and the reply lost';
        is $r->{exit}, 0, 'karr delete exits 0' or diag $r->{stderr};
        like $r->{stdout}, qr/^Deleted task 1\b/m, 'and says it deleted task 1';
        unlike $r->{stderr}, qr/changed on the remote while this command ran/,
            'it does not read its own deletion as a lost race';
        is_deeply cards( $s->{origin} ), [], 'the origin holds no card';
        settled($s);
    };
}

done_testing;
