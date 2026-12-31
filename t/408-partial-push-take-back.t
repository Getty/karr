#!/usr/bin/env perl
use strict;
use warnings;
no warnings 'qw';    # "1,2,3" is one argument
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();

use JSON::MaybeXS ();
use Path::Tiny qw( path );
use TestClosures qw( closures_kill_perl );
use TestDenied qw(
    new_scene run allow refs_dump karr_config can_deny no_atomic race_in_next_push raced );
use App::karr::Git;

# Ticket k408: a guarded push that is not atomic -- a server without atomic
# pushes, or the native route -- can land some of a command's refs and lose the
# race on another, or be denied one. What landed is on the origin, where other
# clones have it: it is not taken back here, no later push undoes it there, and
# karr does not say that nothing was published.
#
# Every scene ends in the same check, settled(): a sync later the origin and
# the clone hold the same board and the cards are still what they were right
# after the command.

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

# { id => title } of every card in a repository.
sub titles {
    my ($dir) = @_;
    my $git = git_at($dir);
    return { map { m{\Arefs/karr/tasks/(\d+)/data\z}
            ? ( $1 => $git->load_task_ref($1)->title ) : () }
        $git->list_refs('refs/karr/tasks/') };
}

# "action id" of every log entry of one identity (a mail address), in order.
sub logged {
    my ( $dir, $email ) = @_;
    $email =~ s/\@/%40/;
    my $git = git_at($dir);
    my $in  = $git->read_ref("refs/karr/log/user/$email") // '';
    return [ map { my $e = JSON::MaybeXS::decode_json($_); "$e->{action} $e->{task_id}" }
        split /\n/, $in ];
}

# What agent a logged after its seed cards.
sub logged_by_a { return [ grep { !/^create [1-3]$/ } @{ logged( $_[0], 'a@karr.test' ) } ] }

sub settled {
    my ( $s, $titles ) = @_;
    my $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'the next karr sync succeeds' or diag $r->{stderr};
    is_deeply titles( $s->{origin} ), $titles, 'and leaves the cards on the origin as they were';
    is refs_dump( $s->{origin}, 'refs/karr' ), refs_dump( $s->{clone}, 'refs/karr' ),
        'the origin and the clone hold the same board';
    return;
}

my $NOTHING = qr/Nothing (?:this command wrote )?was (?:published|changed)/;

subtest 'edit 1,2,3, a race on card 2: 1 and 3 stay published' => sub {
    my $s = new_scene( seed => 3 );
    no_atomic($s);
    race_in_next_push( $s, qw( edit 2 --title from-b ) );

    my $r = run( $s, qw( edit 1,2,3 --title from-a -a k408-note ) );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    my $want = { 1 => 'from-a', 2 => 'from-b', 3 => 'from-a' };

    ok raced($s), 'the race ran (precondition)';
    is $r->{exit}, 1, 'karr edit ends with exit 1';
    is_deeply titles( $s->{origin} ), $want, 'the origin has both edits and the other clone\'s';
    is_deeply titles( $s->{clone} ),  $want, 'and so has this clone';
    unlike $r->{stderr}, $NOTHING, 'karr does not say that nothing was published';
    like $r->{stderr}, qr/^task 2 changed on the remote while this command ran\.$/m, 'it names card 2';
    like $r->{stderr}, qr/^Published before that: task 1, task 3\./m, 'and what was published';
    like $r->{stderr}, qr/^Run the command again for task 2 alone if it still applies\.$/m,
        'and sends the caller back for card 2 alone';
    is_deeply logged_by_a( $s->{origin} ), [ 'edit 1', 'edit 3' ],
        'the log on the origin has the published edits and not the other one';
    settled( $s, $want );

    is run( $s, qw( edit 2 --title from-a -a k408-note ) )->{exit}, 0, 'the edit of card 2, again';
    for my $id ( 1 .. 3 ) {
        my @notes = git_at( $s->{origin} )->load_task_ref($id)->body =~ /k408-note/g;
        is scalar @notes, 1, "card $id has the note once";
    }
    is_deeply logged_by_a( $s->{origin} ), [ 'edit 1', 'edit 3', 'edit 2' ], 'one entry per edit';
};

subtest 'delete 1,2,3, a race on card 2: 1 and 3 stay deleted' => sub {
    my $s = new_scene( seed => 3 );
    no_atomic($s);
    race_in_next_push( $s, qw( edit 2 --title from-b ) );

    my $r = run( $s, qw( delete 1,2,3 --yes ) );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    ok raced($s), 'the race ran (precondition)';
    is $r->{exit}, 1, 'karr delete ends with exit 1';
    is_deeply titles( $s->{origin} ), { 2 => 'from-b' }, 'the origin lost 1 and 3 only';
    is_deeply titles( $s->{clone} ),  { 2 => 'from-b' }, 'and so did this clone';
    unlike $r->{stderr}, $NOTHING, 'karr does not say that nothing was published';
    is_deeply logged_by_a( $s->{origin} ), [ 'delete 1', 'delete 3' ], 'the log says the same';
    settled( $s, { 2 => 'from-b' } );
};

subtest 'create, a race on the new card: one card, one log entry' => sub {
    my $s = new_scene( seed => 1 );
    no_atomic($s);
    race_in_next_push( $s, qw( create from-b ) );

    my $r = run( $s, qw( create from-a ) );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    my $want = { 1 => 'seed 1', 2 => 'from-b', 3 => 'from-a' };

    ok raced($s), 'the race ran (precondition)';
    is $r->{exit}, 0, 'karr create succeeds' or diag $r->{stderr};
    is_deeply titles( $s->{origin} ), $want, 'both cards are there, each once';
    is_deeply logged( $s->{origin}, 'a@karr.test' ), [ 'create 1', 'create 3' ],
        'the log has no entry for the card that was not created';
    is git_at( $s->{origin} )->read_ref('refs/karr/meta/next-id'), 4, 'next-id is past both';
    settled( $s, $want );
};

# Two clones of one user write the same log ref. The card is not in that race.
for my $case (
    [ [qw( create from-a )], [ 'create 1', 'edit 1', 'create 2' ], { 1 => 'from-b', 2 => 'from-a' } ],
    [ [qw( edit 2 --title from-a )], [ 'create 1', 'create 2', 'edit 1', 'edit 2' ],
        { 1 => 'from-b', 2 => 'from-a' }, 2 ],
    # The one that brought the card back: with the delete mirrored and then
    # taken back, card 2 read as a new one here and the next sync sent it.
    [ [qw( delete 2 --yes )], [ 'create 1', 'create 2', 'edit 1', 'delete 2' ],
        { 1 => 'from-b' }, 2 ],
) {
    my ( $argv, $log, $want, $seed ) = @$case;
    subtest "$argv->[0], a race on the log alone: published once, both entries kept" => sub {
        my $s = new_scene( seed => $seed // 1 );
        no_atomic($s);
        race_in_next_push( $s, { email => 'a@karr.test' }, qw( edit 1 --title from-b ) );

        my $r = run( $s, @$argv );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        ok raced($s), 'the race ran (precondition)';
        is $r->{exit}, 0, "karr $argv->[0] succeeds" or diag $r->{stderr};
        is_deeply titles( $s->{origin} ), $want, 'the origin has both changes';
        is_deeply logged( $s->{origin}, 'a@karr.test' ), $log, 'and one entry for each';
        settled( $s, $want );
    };
}

subtest 'edit 1,2,3, card 2 refused by a hook: said card by card' => sub {
    my $s = new_scene( seed => 3 );
    no_atomic($s);
    path("$s->{origin}/hooks/update")->spew_raw(<<'HOOK');
#!/bin/sh
case "$1" in refs/karr/tasks/2/*) exit 1 ;; esac
exit 0
HOOK
    chmod 0755, "$s->{origin}/hooks/update";

    my $r = run( $s, qw( edit 1,2,3 --title from-a ) );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    is $r->{exit}, 1, 'karr edit ends with exit 1';
    is_deeply titles( $s->{origin} ), { 1 => 'from-a', 2 => 'seed 2', 3 => 'from-a' },
        '1 and 3 landed';
    unlike $r->{stdout}, qr/saved in this clone, not on the remote/,
        'the outcome does not call all three unpublished';
    like $r->{stderr}, qr/^Saved in this clone, not on the remote: #2, log\. /m,
        'card 2 and the log are';
    unlink "$s->{origin}/hooks/update";
    settled( $s, { map { $_ => 'from-a' } 1 .. 3 } );
    is_deeply logged_by_a( $s->{origin} ), [ map { "edit $_" } 1 .. 3 ], 'one entry per edit';
};

SKIP: {
    skip 'running as root or on MSWin32: the bare repository cannot be made read-only', 1
        unless can_deny();

    # The log cannot be written, in the two ways a remote's file permissions
    # answer: an existing ref ("Permission denied", denied) and a new one
    # ("unable to create directory", other).
    for my $case (
        [ 'an existing log ref', 'refs/karr/log/user' ],
        [ 'a new log ref',       'refs/karr/log' ],
    ) {
        my ( $what, $dir ) = @$case;
        for my $argv ( [qw( delete 2 --yes )], [qw( edit 2 --title from-a )] ) {
            subtest "$argv->[0] 2, $what the origin cannot write: the card stays published" => sub {
                my $s = new_scene( seed => 3 );
                no_atomic($s);
                if ( $dir eq 'refs/karr/log' ) {
                    local $ENV{KARR_ROLE} = 'user';
                    system( 'git', '-C', $s->{clone}, 'config', 'user.email', 'c@karr.test' );
                    system( 'rm', '-rf', "$s->{origin}/refs/karr/log" );
                    system( 'mkdir', "$s->{origin}/refs/karr/log" );
                    system( 'sh', '-c', "cd '$s->{clone}' && git for-each-ref --format='delete %(refname)' refs/karr/log refs/karr-remote/origin/log | git update-ref --stdin" );
                }
                chmod 0555, "$s->{origin}/$dir" or die 'chmod';

                my $r = run( $s, @$argv );
                diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
                my $want = { 1 => 'seed 1', 3 => 'seed 3',
                    ( $argv->[0] eq 'edit' ? ( 2 => 'from-a' ) : () ) };

                is $r->{exit}, 1, 'exit 1';
                is_deeply titles( $s->{origin} ), $want, 'the card change is on the origin';
                is_deeply titles( $s->{clone} ),  $want, 'and in this clone';
                unlike $r->{stderr}, $NOTHING, 'karr does not say that nothing was published';
                unlike $r->{stderr}, qr/run the command again/i, 'nor asks to run it again';
                chmod 0755, "$s->{origin}/$dir";
                settled( $s, $want );
                my $email = $dir eq 'refs/karr/log' ? 'c@karr.test' : 'a@karr.test';
                is_deeply [ grep { !/^create/ } @{ logged( $s->{origin}, $email ) } ],
                    ["$argv->[0] 2"], 'and the log entry follows, once';
            };
        }
    }

    # Card 2 denied beside two others. git up to 2.50 lands those, newer gits
    # none of them; whatever landed is what the clone has to hold.
    subtest 'edit 1,2,3, card 2 denied: the clone holds what the origin does' => sub {
        my $s = new_scene( seed => 3 );
        no_atomic($s);
        chmod 0555, "$s->{origin}/refs/karr/tasks/2" or die 'chmod';
        my $r = run( $s, qw( edit 1,2,3 --title from-a ) );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        is $r->{exit}, 1, 'karr edit ends with exit 1';
        is karr_config($s)->{'karr.readonly'}, 'denied', 'denied';
        my $there = titles( $s->{origin} );
        note explain $there;
        is_deeply titles( $s->{clone} ), $there, 'the clone holds the same cards';
        if ( $there->{1} eq 'from-a' ) {
            unlike $r->{stderr}, $NOTHING, 'karr does not say that nothing was changed';
            like $r->{stderr}, qr/^Published before that, and not taken back: #1, #3\.$/m,
                'it names what was published';
            like $r->{stderr}, qr/^Then run the command again for #2 alone\./m,
                'and what to run again';
        }
        else {
            like $r->{stderr}, qr/^Nothing was changed/m, 'nothing was changed, and karr says so';
        }
        allow($s);
        settled( $s, $there );
        is_deeply logged_by_a( $s->{origin} ),
            [ map { "edit $_" } grep { $there->{$_} eq 'from-a' } 1 .. 3 ],
            'the log has the published edits only';
    };
}

# The native route sends ref by ref. A lock on card 2 fails that ref alone;
# before the next attempt it is gone and another clone's version is there.
SKIP: {
    skip $TestClosures::NO_CLOSURES, 1 if closures_kill_perl();
    for my $argv ( [qw( edit 1,2,3 --title from-a )], [qw( delete 1,2,3 --yes )] ) {
        subtest "native route, $argv->[0] 1,2,3, a race on card 2" => sub {
            TestClosures::require_native_transport();
            my $s    = new_scene( seed => 3 );
            my $o    = $s->{origin};
            my $card = 'refs/karr/tasks/2/data';
            my $lock = path("$o/$card.lock");
            $lock->parent->mkpath;
            $lock->spew_raw('');

            my $orig = \&App::karr::Git::push;
            my $n    = 0;
            my $r    = do {
                local $ENV{KARR_NO_CLI_FALLBACK} = 1;
                no warnings 'redefine';
                local *App::karr::Git::push = sub {
                    my $ok = $orig->(@_);
                    if ( !$n++ ) {
                        $lock->remove;
                        my $git  = git_at($o);
                        my $task = $git->load_task_ref(2);
                        $task->title('from-b');
                        $git->write_ref( $card, $task->to_markdown );
                    }
                    return $ok;
                };
                run( $s, @$argv );
            };
            diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
            my %mine = $argv->[0] eq 'edit' ? ( 1 => 'from-a', 3 => 'from-a' ) : ();
            my $want = { %mine, 2 => 'from-b' };

            cmp_ok $n, '>=', 2, 'the push went again (precondition)';
            is $r->{exit}, 1, 'exit 1';
            is_deeply titles($o), $want, 'the origin has what landed and the other version of 2';
            is_deeply titles( $s->{clone} ), $want, 'and so has this clone';
            like $r->{stderr}, qr/^Published before that: task 1, task 3\./m, 'and karr says so';
            is_deeply logged_by_a($o), [ "$argv->[0] 1", "$argv->[0] 3" ], 'the log too';
            settled( $s, $want );
        };
    }
}

done_testing;
