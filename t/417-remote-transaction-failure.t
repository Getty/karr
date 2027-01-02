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

use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use TestClosures qw( closures_kill_perl );
use TestDenied qw( new_scene run refs_dump karr_config race_in_next_push raced
    pushes reset_log );
use App::karr::Git;

# Ticket k417: an --atomic push the remote fails as a whole lists every ref as
# refused for the same reason, "atomic transaction failed", whatever went
# wrong. That is what a lost race looks like -- another clone's push landed
# between the advertisement and the transaction -- and also what a remote
# looks like whose ref store could not do it: here the lock file of a ref that
# a killed receive-pack left behind, with nothing on the board changed.
#
# karr read every such push as the lost race. `karr create` took its card back
# and ran again, three times, and ended on "The board kept changing underneath
# this command"; `karr move` was taken back with "task 1 changed on the remote".
# The remote's own line, which names the lock file, was never shown, and every
# write that carried the locked ref went the same way, from every clone, until
# somebody removed a file karr had not named.
#
# Whether a ref is stale is asked of the remote now, not assumed: a push the
# remote failed with every ref still as this clone expected it is a failed
# push -- the remote's message, the change kept in this clone, the command not
# run again -- and only a ref the remote really holds differently is a lost
# race. That one is named alone: the refs that went down beside it, this
# clone's own log entry among them, did not change on the remote.

my $COUNTER = 'refs/karr/meta/next-id';
my $CARD1   = 'refs/karr/tasks/1/data';
my $STALE   = qr/changed on the remote|kept changing|running it again|since this clone last synced/;

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

# { id => title } of every card in a repository.
sub titles {
    my ($dir) = @_;
    my $git = git_at($dir);
    return { map { m{\Arefs/karr/tasks/(\d+)/data\z}
            ? ( $1 => $git->load_task_ref($1)->title ) : () }
        $git->list_refs('refs/karr/tasks/') };
}

sub status { return git_at( $_[0] )->load_task_ref( $_[1] )->status }

# What a receive-pack that was killed inside its ref transaction leaves in the
# origin: the lock file of a ref, empty. It is in the way of a push that
# carries that ref: the id counter for a create, the card for a move.
sub leave_lock {
    my ( $s, $ref ) = @_;
    my $lock = path("$s->{origin}/$ref.lock");
    $lock->parent->mkpath;
    $lock->spew_raw('');
    return $lock;
}

# Whether this git fails an --atomic push as a whole over such a lock, asked of
# plain git in a repository of its own. A ref store that keeps no lock file per
# ref has no such scene to show.
sub lock_fails_the_transaction {
    delete local $ENV{GIT_TRACE};
    my $work = tempdir( CLEANUP => 1 );
    my ( $o, $c ) = ( "$work/o.git", "$work/c" );
    system( 'git', 'init', '-q', '--bare', $o ) == 0 or die 'git init --bare';
    system( 'git', 'init', '-q', $c ) == 0 or die 'git init';
    my $tree = `git -C '$c' hash-object -w -t tree /dev/null`;
    chomp $tree;
    my ( $old, $new ) = map {
        my $oid = `git -C '$c' -c user.name=p -c user.email=p\@karr.test commit-tree $tree -m $_`;
        chomp $oid;
        $oid;
    } qw( old new );
    system("git -C '$c' push -q '$o' $old:$COUNTER $old:refs/karr/config 2>/dev/null") == 0
        or die 'probe: the seeding push failed';
    path("$o/$COUNTER.lock")->spew_raw('');
    my $out = `LC_ALL=C git -C '$c' push --porcelain --atomic '$o' +$new:$COUNTER +$new:refs/karr/config 2>/dev/null`;
    return 2 == ( () = $out =~ /^!.*\(atomic transaction failed\)$/mg ) ? 1 : 0;
}

# A pre-push hook in the clone that appends a line per invocation to a file
# beside the scene's repositories and then exits with $exit (k491). Returns
# the file.
sub pre_push_hook {
    my ( $s, $exit ) = @_;
    my $runs = path("$s->{work}/pre-push.runs");
    my $hook = path("$s->{clone}/.git/hooks/pre-push");
    $hook->parent->mkpath;
    $hook->spew_raw(<<"HOOK");
#!/bin/sh
echo run >> '$runs'
echo 'pre-push hook says no' >&2
exit $exit
HOOK
    chmod 0755, "$hook";
    return $runs;
}

sub hook_runs { return $_[0]->exists ? scalar( () = $_[0]->lines_raw ) : 0 }

# The git pushes in the scene's trace that were dry runs.
sub dry_runs {
    my ($s) = @_;
    return scalar grep { /\btrace: built-in: git '?push'? '?--dry-run/ } $s->{log}->lines_raw;
}

# The end of every lock scene: with the lock gone, one sync publishes what the
# failed push kept in the clone.
sub settles {
    my ( $s, $lock ) = @_;
    $lock->remove;
    my $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'with the lock gone, karr sync succeeds' or diag $r->{stderr};
    is refs_dump( $s->{origin}, 'refs/karr' ), refs_dump( $s->{clone}, 'refs/karr' ),
        'and the origin holds what the clone kept';
    return;
}

SKIP: {
    skip 'this git does not fail an --atomic push over a leftover ref lock', 1
        unless lock_fails_the_transaction();

    subtest 'CLI route, karr create: the failed push is reported, the card is kept' => sub {
        my $s      = new_scene( seed => 1 );
        my $before = refs_dump( $s->{origin}, 'refs/karr' );
        my $lock   = leave_lock( $s, $COUNTER );

        my $r = run( $s, 'create', 'probe' );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        is $r->{exit}, 1, 'exit 1';
        like $r->{stderr}, qr/cannot lock ref '\Q$COUNTER\E'.*next-id\.lock/,
            "the remote's own line is shown, and names the lock file";
        unlike $r->{stderr}, $STALE, 'the board is not said to have changed on the remote';
        is_deeply titles( $s->{clone} ), { 1 => 'seed 1', 2 => 'probe' },
            'the command ran once: one new card, kept in this clone';
        is git_at( $s->{clone} )->read_ref($COUNTER) =~ s/\s+\z//r, 3,
            'and the id counter moved once';
        # Recorded as 'other', and answered all the same: the remote refused
        # every ref of the push ("[remote rejected] (atomic transaction
        # failed)"), so the card is not there, and the line says so (k529).
        like $r->{stderr}, qr/^Saved in this clone, not on the remote: #2\b/m,
            'karr says that the card is saved here, and not on the remote';
        is karr_config($s)->{'karr.lastpushanswered'}, 'yes',
            'and records that the remote answered';
        is refs_dump( $s->{origin}, 'refs/karr' ), $before, 'the origin is as it was';
        is karr_config($s)->{'karr.lastpushfailure'}, 'other',
            'the failure is recorded as a failed push, not as a stale one';
        settles( $s, $lock );
    };

    subtest 'CLI route, karr move: the failed push is reported, the move is kept' => sub {
        my $s      = new_scene( seed => 1 );
        my $before = refs_dump( $s->{origin}, 'refs/karr' );
        my $lock   = leave_lock( $s, $CARD1 );

        my $r = run( $s, 'move', '1', 'todo' );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        is $r->{exit}, 1, 'exit 1';
        like $r->{stderr}, qr/cannot lock ref '\Q$CARD1\E'.*data\.lock/,
            "the remote's own line is shown, and names the lock file";
        unlike $r->{stderr}, $STALE, 'the board is not said to have changed on the remote';
        unlike $r->{stderr}, qr/taken back/, 'nothing is taken back';
        is status( $s->{clone}, 1 ), 'todo', 'the move is kept in this clone';
        like $r->{stderr}, qr/^Saved in this clone, not on the remote: #1\b/m,
            'karr says that the card is saved here, and not on the remote';
        is refs_dump( $s->{origin}, 'refs/karr' ), $before, 'the origin is as it was';
        settles( $s, $lock );
        is status( $s->{origin}, 1 ), 'todo', 'the move is published';
    };

    # The lease question after the failed push is karr's own, not a push the
    # user asked for: the clone's pre-push hook stays out of it (k491).
    subtest 'CLI route, the lease dry run does not run the pre-push hook' => sub {
        my $s    = new_scene( seed => 1 );
        my $runs = pre_push_hook( $s, 0 );
        my $lock = leave_lock( $s, $COUNTER );
        reset_log($s);

        my $r = run( $s, 'create', 'probe' );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        is $r->{exit}, 1, 'exit 1';
        is dry_runs($s), 3, 'the remote was asked about the leases after each attempt (precondition)';
        is pushes($s) - dry_runs($s), 3, 'three real push attempts (precondition)';
        is hook_runs($runs), 3, 'the pre-push hook ran once per push attempt';
        $lock->remove;
    };

    subtest 'CLI route, App::karr::Git->push: neither stale nor a per-ref rejection' => sub {
        my $s    = new_scene( seed => 1 );
        my $git  = git_at( $s->{clone} );
        my $task = $git->load_task_ref(1);
        $task->title('from-a');
        $git->write_ref( $CARD1, $task->to_markdown );
        my $lock = leave_lock( $s, $CARD1 );

        ok !$git->push, 'the push fails';
        is_deeply $git->push_stale,      [], 'no ref is reported stale';
        is_deeply $git->push_rejections, [], 'and none as refused for a reason of its own';
        is $git->push_failure->{class}, 'other', 'the failure class is other';
        like $git->last_error, qr/cannot lock ref '\Q$CARD1\E'.*data\.lock/,
            "last_error carries the remote's line";
        $lock->remove;
        ok $git->push, 'with the lock gone the same push lands' or diag $git->last_error;
    };
}

# The native route sends ref by ref and hears the reason of each: it never read
# the lock as a lost race. Pinned, so that both routes are held to the same
# answers: the message, the change kept, nothing run again.
SKIP: {
    skip $TestClosures::NO_CLOSURES, 1 if closures_kill_perl();
    for my $case (
        [ [qw( create probe )], $COUNTER, { 1 => 'seed 1', 2 => 'probe' }, 'backlog' ],
        [ [qw( move 1 todo )],  $CARD1,   { 1 => 'seed 1' },               'todo' ],
    ) {
        my ( $argv, $ref, $cards, $status ) = @$case;
        subtest "native route, karr $argv->[0]: the failed push is reported, the change is kept" => sub {
            TestClosures::require_native_transport();
            my $s    = new_scene( seed => 1 );
            my $lock = leave_lock( $s, $ref );

            my $r = do {
                local $ENV{KARR_NO_CLI_FALLBACK} = 1;
                run( $s, @$argv );
            };
            diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

            is $r->{exit}, 1, 'exit 1';
            like $r->{stderr}, qr/\Q$ref\E: .*\Q$ref\E\.lock/,
                "the remote's reason is shown, and names the lock file";
            unlike $r->{stderr}, $STALE, 'the board is not said to have changed on the remote';
            unlike $r->{stderr}, qr/taken back/, 'nothing is taken back';
            is_deeply titles( $s->{clone} ), $cards, 'the command ran once, its change kept in this clone';
            is status( $s->{clone}, 1 ), $status, 'card 1 is where the command left it';
            like $r->{stderr}, qr/^Saved in this clone, not on the remote: /m,
                'karr says what is saved here';
            settles( $s, $lock );
        };
    }
}

# A race is still a race: what another clone puts on the origin between the
# advertisement and the transaction fails the --atomic push in the same words
# as the lock, and the remote then holds a ref differently.
subtest 'CLI route, a card created on the remote during the push: stale, create runs again' => sub {
    my $s = new_scene( seed => 1 );
    race_in_next_push( $s, 'create', 'from-b' );

    my $r = run( $s, 'create', 'from-a' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    ok raced($s), 'the race ran (precondition)';
    is $r->{exit}, 0, 'karr create succeeds' or diag $r->{stderr};
    is scalar( () = $r->{stderr} =~ /task 2 changed on the remote while this command ran; running it again/g ),
        1, 'the lost race is named, and the command ran again once';
    is_deeply titles( $s->{origin} ), { 1 => 'seed 1', 2 => 'from-b', 3 => 'from-a' },
        "the origin has clone b's card and this one's after it";
    is refs_dump( $s->{origin}, 'refs/karr' ), refs_dump( $s->{clone}, 'refs/karr' ),
        'and the clone holds the same board';
};

subtest 'CLI route, a card edited on the remote during the push: stale, move is taken back' => sub {
    my $s = new_scene( seed => 1 );
    race_in_next_push( $s, qw( edit 1 --title from-b ) );

    my $r = run( $s, 'move', '1', 'todo' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    ok raced($s), 'the race ran (precondition)';
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/task 1 changed on the remote while this command ran\.$/m,
        'karr says that the card changed';
    # Its own log entry went down with the transaction; nobody changed it.
    unlike $r->{stderr}, qr{log/user/.* changed on the remote},
        'and names no ref the remote still holds as this clone expected it';
    is_deeply titles( $s->{clone} ), { 1 => 'from-b' }, "this clone holds clone b's version";
    is status( $s->{clone}, 1 ), 'backlog', 'and the move was taken back';
};

# The real push still runs the clone's pre-push hook, and a hook that refuses
# still stops it.
subtest 'CLI route, a failing pre-push hook fails the push' => sub {
    my $s      = new_scene( seed => 1 );
    my $before = refs_dump( $s->{origin}, 'refs/karr' );
    my $runs   = pre_push_hook( $s, 1 );
    reset_log($s);

    my $r = run( $s, 'create', 'probe' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/pre-push hook says no/, 'the hook' . "'" . 's own line is shown';
    is dry_runs($s), 0, 'no lease question for a push that never reached the remote';
    ok pushes($s), 'a push was tried';
    is hook_runs($runs), pushes($s), 'the hook ran for every push';
    is refs_dump( $s->{origin}, 'refs/karr' ), $before, 'the origin is as it was';
};

done_testing;
