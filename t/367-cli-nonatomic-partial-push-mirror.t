#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
require_git_c();
use TestDenied qw( new_scene run reset_log karr_config can_deny );
use Path::Tiny qw( path );
use App::karr::Git;

# Ticket k367: the guarded board push goes through the git CLI with --atomic,
# and a server that does not support atomic pushes gets it again without, ref
# by ref (_push_guarded_cli). That push can land partly, the same shape k348
# fixed for the native route: the refs the remote took are on the remote, and
# the remote-tracking mirror (refs/karr-remote/origin/*) has to say so. Without
# it the saved-here line names refs the remote already holds, and the next
# guarded push sends them again under an expectation the remote no longer
# meets.
#
# The old server is a bare origin with receive.advertiseAtomic=false ("the
# receiving end does not support --atomic push"); the partial landing is an
# update hook, which receive-pack runs per ref, declining refs/karr/tasks/*.

sub rev {
    my ( $repo, $ref ) = @_;
    my $oid = `git -C '$repo' rev-parse --verify -q '$ref'`;
    chomp $oid;
    return $oid;
}

sub log_refs {
    my ($repo) = @_;
    my %refs = map { chomp; split / / }
        `git -C '$repo' for-each-ref --format='%(refname) %(objectname)' refs/karr/log`;
    return \%refs;
}

sub no_atomic {
    my ($s) = @_;
    system( 'git', '-C', $s->{origin}, 'config', 'receive.advertiseAtomic', 'false' ) == 0
        or die 'git config receive.advertiseAtomic';
    return;
}

# The board's pushes in the scene's git trace: [ with --atomic, without ].
sub push_kinds {
    my ($s) = @_;
    my @pushes = grep { /\btrace: built-in: git '?push'?(?:\s|$)/ }
        ( $s->{log}->exists ? $s->{log}->lines_raw : () );
    return [ scalar( grep { /--atomic/ } @pushes ), scalar( grep { !/--atomic/ } @pushes ) ];
}

subtest 'a card refused by the update hook, next-id and log landed' => sub {
    my $s = new_scene( seed => 1 );
    my ( $o, $c ) = @{$s}{qw( origin clone )};
    no_atomic($s);
    path("$o/hooks/update")->spew_raw(<<'HOOK');
#!/bin/sh
case "$1" in
  refs/karr/tasks/*) echo "k367: no cards here" >&2; exit 1 ;;
esac
exit 0
HOOK
    chmod 0755, "$o/hooks/update";

    reset_log($s);
    my $r = run( $s, 'create', 'probe' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is_deeply push_kinds($s), [ 1, 1 ],
        'the --atomic push was refused by the old server and sent again without';
    is $r->{exit}, 1, 'karr create ends with exit 1';
    is rev( $o, 'refs/karr/meta/next-id' ), rev( $c, 'refs/karr/meta/next-id' ),
        'next-id reached the origin';
    is_deeply log_refs($o), log_refs($c), 'the activity log reached the origin';
    is rev( $o, 'refs/karr/tasks/2/data' ), '', 'the card did not';

    is rev( $c, 'refs/karr-remote/origin/meta/next-id' ), rev( $c, 'refs/karr/meta/next-id' ),
        'the mirror holds the next-id the push put on the remote';
    my $log = log_refs($c);
    for my $ref ( sort keys %$log ) {
        ( my $mirrored = $ref ) =~ s{\Arefs/karr/}{refs/karr-remote/origin/};
        is rev( $c, $mirrored ), $log->{$ref}, "the mirror holds $ref as pushed";
    }
    is rev( $c, 'refs/karr-remote/origin/tasks/2/data' ), '',
        'the mirror has no card #2';

    my $unpublished = App::karr::Git->new( dir => $c )->unpublished_refs('origin');
    is_deeply [ sort keys %$unpublished ], ['refs/karr/tasks/2/data'],
        'unpublished_refs names only the refused card ref';

    like $r->{stderr}, qr/^Saved in this clone, not on the remote: #2\. /m,
        'the saved-here line names #2 alone';
    unlike $r->{stderr}, qr/not on the remote: [^\n]*(?:log|next-id)/,
        'it does not name log or next-id, which the remote holds';
    my $cfg = karr_config($s);
    ok !scalar( grep { /^karr\.readonly/ } keys %$cfg ), 'the clone stays writable'
        or diag explain $cfg;

    # Once the remote takes cards again, sync sends the card alone: the landed
    # refs agree with the mirror and are not sent under a stale expectation.
    unlink "$o/hooks/update";
    my $sync = run( $s, 'sync' );
    is $sync->{exit}, 0, 'karr sync succeeds' or diag $sync->{stderr};
    is rev( $o, 'refs/karr/tasks/2/data' ), rev( $c, 'refs/karr/tasks/2/data' ),
        'the card is on the origin';
    is_deeply( App::karr::Git->new( dir => $c )->unpublished_refs('origin'), {},
        'nothing is left unpublished' );
};

subtest 'a stale ref and a fresh one: the fresh one landed and is mirrored' => sub {
    my $s = new_scene( seed => 1 );
    my ( $o, $c ) = @{$s}{qw( origin clone )};
    no_atomic($s);

    my $empty_tree = `git -C '$c' hash-object -t tree /dev/null`;
    chomp $empty_tree;
    my $commit = sub {
        my $oid = `git -C '$c' commit-tree $empty_tree -m '$_[0]'`;
        chomp $oid;
        return $oid;
    };

    # Another clone published card #1 since this one last synced: a plain git
    # push, which leaves this clone's mirror where it was.
    my $theirs = $commit->('theirs');
    system( 'git', '-C', $c, 'push', '-q', 'origin', "+$theirs:refs/karr/tasks/1/data" ) == 0
        or die 'git push theirs';

    my $ours  = $commit->('ours');
    my $fresh = $commit->('fresh');
    system( 'git', '-C', $c, 'update-ref', 'refs/karr/tasks/1/data', $ours ) == 0
        or die 'update-ref ours';
    system( 'git', '-C', $c, 'update-ref', 'refs/karr/meta/k367-probe', $fresh ) == 0
        or die 'update-ref fresh';

    reset_log($s);
    my $git = App::karr::Git->new( dir => $c );
    ok !$git->push('origin'), 'the push reports failure';
    is_deeply push_kinds($s), [ 1, 1 ],
        'the --atomic push was refused by the old server and sent again without';
    is_deeply $git->push_stale, ['refs/karr/tasks/1/data'], 'card #1 is stale';

    is rev( $o, 'refs/karr/meta/k367-probe' ), $fresh, 'the fresh ref landed';
    is rev( $o, 'refs/karr/tasks/1/data' ), $theirs, "the stale one kept the other clone's value";
    is rev( $c, 'refs/karr-remote/origin/meta/k367-probe' ), $fresh,
        'the mirror holds the fresh ref as pushed';
    isnt rev( $c, 'refs/karr-remote/origin/tasks/1/data' ), $ours,
        'the mirror does not claim card #1 as pushed';
    is_deeply [ sort keys %{ $git->unpublished_refs('origin') } ], ['refs/karr/tasks/1/data'],
        'unpublished_refs names only the stale card ref';
};

# The k347 shape without --atomic: the remote's ref store cannot create the
# card's directory, so the card fails with "unable to create directory" and the
# push stays the 'other' failure k347 made it -- but next-id and the log entry
# landed beside it, and those are mirrored all the same.
subtest 'a card the remote cannot create a directory for, the rest landed' => sub {
    plan skip_all => 'running as root or on MSWin32: the bare repository cannot be made read-only'
        unless can_deny();
    my $s = new_scene( seed => 1 );
    my ( $o, $c ) = @{$s}{qw( origin clone )};
    no_atomic($s);
    system( 'chmod', '-R', 'a-w', "$o/refs/karr/tasks" );

    my $r = run( $s, 'create', 'probe' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is $r->{exit}, 1, 'karr create ends with exit 1';
    like $r->{stderr}, qr/unable to create directory/, 'the remote diagnostic is kept';
    is karr_config($s)->{'karr.lastpushfailure'}, 'other', "the verdict stays 'other' (k347)";
    is rev( $o, 'refs/karr/meta/next-id' ), rev( $c, 'refs/karr/meta/next-id' ),
        'next-id reached the origin';
    is rev( $c, 'refs/karr-remote/origin/meta/next-id' ), rev( $c, 'refs/karr/meta/next-id' ),
        'and the mirror holds it';
    is_deeply [ sort keys %{ App::karr::Git->new( dir => $c )->unpublished_refs('origin') } ],
        ['refs/karr/tasks/2/data'], 'unpublished_refs names only the card ref';
    like $r->{stderr}, qr/^Saved in this clone, not on the remote: #2\. /m,
        'the saved-here line names #2 alone';
};

# A denial is the exception: the command's change is taken back, and a mirror
# that claimed the refs which landed beside the refused one would make the
# next push rewind them on the remote. Here the card's own directory is
# read-only, so its lock file cannot be created ("Permission denied", the
# remote's files: denied) while the log entry lands. The mirror stays where it
# was, agreeing with the taken-back clone; the next pull adopts the log entry.
subtest 'denied with a landed log entry: nothing mirrored, nothing to rewind' => sub {
    plan skip_all => 'running as root or on MSWin32: the bare repository cannot be made read-only'
        unless can_deny();
    my $s = new_scene( seed => 1 );
    my ( $o, $c ) = @{$s}{qw( origin clone )};
    no_atomic($s);
    my $log_before = log_refs($c);
    system( 'chmod', '-R', 'a-w', "$o/refs/karr/tasks" );

    my $r = run( $s, 'edit', '1', '--title', 'renamed' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is $r->{exit}, 1, 'karr edit ends with exit 1';
    is karr_config($s)->{'karr.readonly'}, 'denied', 'the push was denied';
    my ($log_ref) = keys %$log_before;
    isnt rev( $o, $log_ref ), $log_before->{$log_ref}, 'the log entry did reach the origin';
    is_deeply log_refs($c), $log_before, 'the clone took its log entry back';
    my $log = log_refs($c);
    for my $ref ( sort keys %$log ) {
        ( my $mirrored = $ref ) =~ s{\Arefs/karr/}{refs/karr-remote/origin/};
        is rev( $c, $mirrored ), $log->{$ref}, "the mirror still agrees with $ref";
    }
    is_deeply( App::karr::Git->new( dir => $c )->unpublished_refs('origin'), {},
        'nothing is left to publish, so nothing gets rewound' );
};

done_testing;
