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
use TestKarr qw( run_karr );
require_git_c();

use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use App::karr::Git;

# Ticket k526: a remote with two push URLs. git sends a push to every one of
# them and answers with one block per URL:
#
#   To /srv/one.git
#   !  <oid>:refs/karr/tasks/2/data   [remote rejected] (pre-receive hook declined)
#   Done
#   To /srv/two.git
#   =  <oid>:refs/karr/tasks/2/data   [up to date]
#   Done
#
# karr read that answer ref by ref without asking which URL a line came from,
# so the '=' of the second URL made the card "on the remote" and put it into
# the mirror (refs/karr-remote/*), although the first URL -- the repository
# this clone fetches from -- had just refused it. The next pull found the card
# on the board and in the mirror but not in the fetch, which reads as "deleted
# on the remote", and deleted it: no message, no conflict ref, no tombstone.
#
# A ref is on the remote when every push URL took it. One that any URL
# refused, or that a URL gave no answer about (git stops the whole push at the
# first URL it cannot talk to, and the URLs behind it get no block at all), is
# not mirrored, not updated, and goes out again with the next push.
#
# With one push URL there is one block and nothing changes:
# t/367-cli-nonatomic-partial-push-mirror.t and
# t/515-failed-atomic-push-not-mirrored.t keep their claims.
#
# The scene: two bare repositories, 'one' and 'two'. The clone fetches from
# 'one'; where it pushes to is set per block. A repository refuses through a
# pre-receive hook that exits 1 -- a refusal of the refs themselves ("remote
# rejected"), on every platform and for root as well, where a read-only
# directory would be a denial (the clone goes read-only and takes its change
# back, which is another story) and stops nobody who is root.

my $CARD     = 'refs/karr/tasks/2/data';
my $MIRRORED = 'refs/karr-remote/origin/tasks/2/data';
my $COUNTER  = 'refs/karr/meta/next-id';

sub _rev {
    my ( $dir, $ref ) = @_;
    my $oid = `git -C '$dir' rev-parse -q --verify '$ref' 2>/dev/null`;
    return $oid =~ /\A([0-9a-f]{40})/ ? $1 : '';
}

sub _data {
    my ( $dir, $ref ) = @_;
    my $text = `git -C '$dir' show '$ref:data' 2>/dev/null`;
    return defined $text ? $text : '';
}

sub _said {
    my ($r) = @_;
    return "stdout: $r->{stdout}\nstderr: $r->{stderr}";
}

sub _refuse {
    my ($repo) = @_;
    path("$repo/hooks/pre-receive")->spew_raw(<<'HOOK');
#!/bin/sh
echo "k526: this repository takes nothing" >&2
exit 1
HOOK
    chmod 0755, "$repo/hooks/pre-receive" or die "chmod pre-receive: $!";
    return;
}

sub _take_again {
    my ($repo) = @_;
    unlink "$repo/hooks/pre-receive" or die "unlink pre-receive: $!";
    return;
}

# Whether a pre-receive hook of a repository under the temp directory runs and
# refuses: asked of plain git, never of karr.
sub _hook_refuses {
    my $work = tempdir( 'k526-probe-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    my ( $o, $c ) = ( "$work/o.git", "$work/c" );
    system( 'git', 'init', '-q', '--bare', $o ) == 0 or return 0;
    system( 'git', 'init', '-q', $c ) == 0 or return 0;
    _refuse($o);
    my $tree = `git -C '$c' hash-object -w -t tree /dev/null`;
    chomp $tree;
    my $oid = `git -C '$c' -c user.name=p -c user.email=p\@karr.test commit-tree $tree -m probe`;
    chomp $oid;
    return 0 unless $oid =~ /\A[0-9a-f]{40}\z/;
    my $out = `git -C '$c' push --porcelain '$o' $oid:refs/karr/probe 2>/dev/null`;
    return 0 unless $? >> 8;
    return 0 unless $out =~ /^!\t[^\t]*\t.*pre-receive hook declined/m;
    return _rev( $o, 'refs/karr/probe' ) eq '' ? 1 : 0;
}

sub _push_urls {
    my ( $s, @urls ) = @_;
    # Exit 5 where there is none yet.
    system( 'git', '-C', $s->{a}, 'config', '--unset-all', 'remote.origin.pushurl' );
    for my $url (@urls) {
        system( 'git', '-C', $s->{a}, 'config', '--add', 'remote.origin.pushurl', $url ) == 0
            or die "cannot add the push URL $url";
    }
    return;
}

# one.git and two.git with the same published board -- a seed card, number 1
# -- and the clone a/, which fetches from one.git and pushes to both, one.git
# first. ref_by_ref => 1 makes both servers that take no atomic push (k367).
sub _scene {
    my (%opt) = @_;
    my $work = tempdir( 'k526-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    my %s = ( work => $work, one => "$work/one.git", two => "$work/two.git", a => "$work/a" );
    for my $bare ( @s{qw( one two )} ) {
        system( 'git', 'init', '-q', '--bare', $bare ) == 0 or die "cannot create $bare";
        next unless $opt{ref_by_ref};
        system( 'git', '-C', $bare, 'config', 'receive.advertiseAtomic', 'false' ) == 0
            or die 'git config receive.advertiseAtomic';
    }
    system("git clone -q '$s{one}' '$s{a}' 2>/dev/null") == 0 or die 'cannot clone';
    system( 'git', '-C', $s{a}, 'config', 'user.email', 'dev@karr.test' ) == 0 or die;
    system( 'git', '-C', $s{a}, 'config', 'user.name',  'Dev' ) == 0 or die;
    _push_urls( \%s, @s{qw( one two )} );
    for my $setup (
        [ 'init',   '--name', 'K526' ],
        [ 'create', 'seed', '--status', 'todo' ],
        ['sync'],
    ) {
        my $r = run_karr( '.', '--dir', $s{a}, @$setup );
        die "setup 'karr @$setup' failed: $r->{stdout}$r->{stderr}" if $r->{exit};
    }
    for my $bare ( @s{qw( one two )} ) {
        die "setup: the board did not reach $bare" if _rev( $bare, 'refs/karr/tasks/1/data' ) eq '';
    }
    return \%s;
}

# The card where a push that not every URL took leaves it: on the board of
# the clone, not in the mirror, named as still to be published, its number
# not handed out again.
sub _kept_unpublished {
    my ( $s, $oid, $when ) = @_;
    is( _rev( $s->{a}, $CARD ), $oid, "$when: the card is on the board of the clone" );
    is( _rev( $s->{a}, $MIRRORED ), '', "$when: the mirror does not hold it" );
    ok( exists App::karr::Git->new( dir => $s->{a} )->unpublished_refs('origin')->{$CARD},
        "$when: it is still to be published" );
    like( _data( $s->{a}, $COUNTER ), qr/\A3\s*\z/, "$when: the id counter stays past it" );
    return;
}

plan skip_all => 'a pre-receive hook of a repository in the temp directory does not run here '
    . '(no POSIX shell, or a temp directory mounted noexec)'
    unless _hook_refuses();

my @ROUTES = (
    [ 'atomic push',     0 ],
    [ 'push ref by ref', 1 ],
);

# The incident. The repository the clone fetches from refuses, the other push
# URL takes: create, sync, sync.
for my $route (@ROUTES) {
    my ( $name, $ref_by_ref ) = @$route;
    subtest "$name: the fetch repository refuses, the other URL takes -- the card stays" => sub {
        my $s = _scene( ref_by_ref => $ref_by_ref );
        my $a = $s->{a};
        _refuse( $s->{one} );

        my $create = run_karr( '.', '--dir', $a, 'create', 'the card', '--status', 'todo' );
        is( $create->{exit}, 1, 'create ends with exit 1' ) or diag _said($create);
        like( $create->{stdout},
            qr/^Created task 2 \(saved in this clone, not on the remote\): the card$/m,
            'and says the card is not on the remote' ) or diag _said($create);
        like( $create->{stderr}, qr/^Saved in this clone, not on the remote: #2, log, next-id\./m,
            'naming the card, the log and the counter' ) or diag _said($create);
        # Refs, not answers: the other URL's lines about the same refs are no
        # refs of their own. Ref by ref the log is not sent beside a refused
        # card (k408), so that push has two.
        my $refs = $ref_by_ref ? 2 : 3;
        like( $create->{stderr}, qr/^\s*git push failed: the remote 'origin' rejected all $refs refs:$/m,
            "the refusal counts the $refs refs of the push once each" ) or diag _said($create);

        my $oid = _rev( $a, $CARD );
        isnt( $oid, '', 'card 2 is in the clone' );
        is( _rev( $s->{one}, $CARD ), '', 'the fetch repository does not have it (the scenario)' );
        is( _rev( $s->{two}, $CARD ), $oid, 'the other push URL took it (the scenario)' );
        _kept_unpublished( $s, $oid, 'after create' );

        for my $n ( 1, 2 ) {
            my $sync = run_karr( '.', '--dir', $a, 'sync' );
            is( $sync->{exit}, 1, "sync $n ends with exit 1" ) or diag _said($sync);
            like( $sync->{stderr}, qr/^Push rejected by the remote\.$/m,
                "sync $n says the push was rejected" ) or diag _said($sync);
            like( $sync->{stderr}, qr/^Saved in this clone, not on the remote: #2, log, next-id\./m,
                "sync $n names the card as not on the remote" ) or diag _said($sync);
            _kept_unpublished( $s, $oid, "after sync $n" );
        }

        my $shown = run_karr( '.', '--dir', $a, 'show', '2' );
        is( $shown->{exit}, 0, 'karr show 2 finds the card' ) or diag _said($shown);

        # Once every URL takes it, it is on the remote and in the mirror.
        _take_again( $s->{one} );
        my $sync = run_karr( '.', '--dir', $a, 'sync' );
        is( $sync->{exit}, 0, 'once the fetch repository takes pushes again, sync succeeds' )
            or diag _said($sync);
        is( _rev( $s->{one}, $CARD ), $oid, 'the card is on the fetch repository' );
        is( _rev( $s->{two}, $CARD ), $oid, 'and on the other push URL' );
        is( _rev( $a, $MIRRORED ), $oid, 'the mirror holds it' );
        is_deeply( App::karr::Git->new( dir => $a )->unpublished_refs('origin'), {},
            'nothing is left unpublished' );
    };
}

# The same answer, asked of the push itself, on the route where a failed push
# can have written refs (k367). push_updated is what a karr-foundation step
# claim is won on: a ref one URL refused has not been updated, whatever the
# other URL wrote.
subtest 'App::karr::Git->push, ref by ref: a ref one URL refused is neither landed nor updated' => sub {
    my $s = _scene( ref_by_ref => 1 );
    my $a = $s->{a};
    my $made = run_karr( '.', '--dir', $a, 'create', 'the card', '--status', 'todo', '--local-only' );
    is( $made->{exit}, 0, 'a card written to the clone alone' ) or diag _said($made);
    my $oid = _rev( $a, $CARD );
    _refuse( $s->{one} );

    my $git = App::karr::Git->new( dir => $a );
    ok( !$git->push('origin'), 'the push fails' );
    is( $git->push_failure->{class}, 'rejected', 'as a rejection' );
    is( _rev( $s->{two}, $CARD ), $oid, 'the other push URL wrote the card (the scenario)' );
    ok( $git->push_sent($CARD), 'the card was part of the push' );
    ok( !$git->push_updated($CARD), 'and was not updated' );
    ok( !$git->push_updated($COUNTER), 'nor was the id counter' );
    is( _rev( $a, $MIRRORED ), '', 'the mirror has no card 2' );
    is_deeply( [ sort grep { !m{/log/} } keys %{ $git->unpublished_refs('origin') } ],
        [ $COUNTER, $CARD ], 'card and counter are still to be published' );

    _take_again( $s->{one} );
    ok( $git->push('origin'), 'the next push, which every URL takes, goes through' )
        or diag $git->last_error;
    is( _rev( $s->{one}, $CARD ), $oid, 'the card is on the fetch repository' );
    is( _rev( $a, $MIRRORED ), $oid, 'and in the mirror' );
};

# The other way round: the repository the clone fetches from takes the card
# and the other push URL refuses it. Nothing is lost here, before or after
# k526; what the rule adds is that the failed push itself mirrors nothing.
#
# Not pinned: what the syncs afterwards say. Their pull finds the card on the
# fetch repository as it is in the clone and moves the mirror there, so the
# push has nothing left to send and the other URL stays without the card. The
# mirror is one per remote and cannot say which URL lacks what.
for my $route (@ROUTES) {
    my ( $name, $ref_by_ref ) = @$route;
    subtest "$name: the fetch repository takes, the other URL refuses -- nothing is lost" => sub {
        my $s = _scene( ref_by_ref => $ref_by_ref );
        my $a = $s->{a};
        _refuse( $s->{two} );

        my $create = run_karr( '.', '--dir', $a, 'create', 'the card', '--status', 'todo' );
        is( $create->{exit}, 1, 'create ends with exit 1' ) or diag _said($create);
        like( $create->{stderr}, qr/^Push rejected by the remote\.$/m,
            'and says the push was rejected' ) or diag _said($create);
        my $oid = _rev( $a, $CARD );
        isnt( $oid, '', 'card 2 is in the clone' );
        is( _rev( $s->{one}, $CARD ), $oid, 'the fetch repository took it (the scenario)' );
        is( _rev( $s->{two}, $CARD ), '', 'the other push URL does not have it (the scenario)' );
        is( _rev( $a, $MIRRORED ), '', 'the failed push mirrored nothing' );

        for my $n ( 1, 2 ) {
            my $sync = run_karr( '.', '--dir', $a, 'sync' );
            note "sync $n: exit $sync->{exit}";
            is( _rev( $a, $CARD ), $oid, "after sync $n: the card is on the board of the clone" );
            is( _rev( $s->{one}, $CARD ), $oid, "after sync $n: and on the fetch repository" );
            like( _data( $a, $COUNTER ), qr/\A3\s*\z/, "after sync $n: the id counter stays past it" );
        }
        my $shown = run_karr( '.', '--dir', $a, 'show', '2' );
        is( $shown->{exit}, 0, 'karr show 2 finds the card' ) or diag _said($shown);
    };
}

# A URL that gives no answer. git ends the push at the first URL it cannot
# talk to: the URLs before it have their blocks, that one and all behind it
# have none. The clone pushes to two.git, which takes the card, and then to a
# path that is no repository; it fetches from one.git, which never sees the
# card. The '=' two.git answers on the second attempt is no word about
# one.git.
for my $route (@ROUTES) {
    my ( $name, $ref_by_ref ) = @$route;
    subtest "$name: one URL takes, the next gives no answer -- the card stays" => sub {
        my $s = _scene( ref_by_ref => $ref_by_ref );
        my $a = $s->{a};
        _push_urls( $s, $s->{two}, "$s->{work}/nowhere.git" );

        my $create = run_karr( '.', '--dir', $a, 'create', 'the card', '--status', 'todo' );
        is( $create->{exit}, 1, 'create ends with exit 1' ) or diag _said($create);
        unlike( $create->{stderr}, qr/^Push succeeded/m, 'and reports no push that succeeded' )
            or diag _said($create);
        like( $create->{stderr}, qr/^Saved in this clone, [^:\n]*on the remote: #2, log, next-id\./m,
            'the card, the log and the counter are named as saved in this clone' )
            or diag _said($create);

        my $oid = _rev( $a, $CARD );
        isnt( $oid, '', 'card 2 is in the clone' );
        is( _rev( $s->{one}, $CARD ), '', 'the fetch repository does not have it (the scenario)' );
        is( _rev( $s->{two}, $CARD ), $oid, 'the URL that answered took it (the scenario)' );
        _kept_unpublished( $s, $oid, 'after create' );

        for my $n ( 1, 2 ) {
            my $sync = run_karr( '.', '--dir', $a, 'sync' );
            is( $sync->{exit}, 1, "sync $n ends with exit 1" ) or diag _said($sync);
            unlike( $sync->{stderr}, qr/^Push succeeded/m, "sync $n reports no push that succeeded" )
                or diag _said($sync);
            _kept_unpublished( $s, $oid, "after sync $n" );
        }
        my $shown = run_karr( '.', '--dir', $a, 'show', '2' );
        is( $shown->{exit}, 0, 'karr show 2 finds the card' ) or diag _said($shown);
    };
}

# A deletion is read the same way. git refuses the deletion of a ref the
# remote no longer has as "stale info", and the remote is asked whether the
# ref is gone, which counts as landed (k486). Here two.git has lost card 1,
# the path behind it gives no answer, and one.git -- where the clone fetches
# -- still holds the card. The deletion has not landed: its record stays, and
# the next pull does not bring the card back as one the remote has new.
subtest 'a deletion one URL already has and the next gives no answer about has not landed' => sub {
    my $s = _scene();
    my $a = $s->{a};
    my $card    = 'refs/karr/tasks/1/data';
    my $mirror  = 'refs/karr-remote/origin/tasks/1/data';
    my $was     = _rev( $a, $card );
    isnt( $was, '', 'card 1 is on the board (precondition)' );
    system( 'git', '-C', $s->{two}, 'update-ref', '-d', $card ) == 0
        or die 'cannot take card 1 off two.git';
    _push_urls( $s, $s->{two}, "$s->{work}/nowhere.git" );

    my $deleted = run_karr( '.', '--dir', $a, 'delete', '1', '--yes', '--local-only' );
    is( $deleted->{exit}, 0, 'card 1 deleted in the clone alone' ) or diag _said($deleted);
    is( _rev( $a, $card ), '', 'it is off the board of the clone' );

    my $git = App::karr::Git->new( dir => $a );
    ok( !$git->push('origin'), 'the push fails' );
    is( _rev( $a, $mirror ), $was, 'the mirror still holds card 1' );
    is( $git->unpublished_refs('origin')->{$card}, 'deleted',
        'the deletion is still to be published' );

    my $sync = run_karr( '.', '--dir', $a, 'sync' );
    is( $sync->{exit}, 1, 'sync ends with exit 1' ) or diag _said($sync);
    is( _rev( $s->{one}, $card ), $was, 'the fetch repository still has card 1 (the scenario)' );
    is( _rev( $a, $card ), '', 'and the pull did not bring it back to the board' );
    is( App::karr::Git->new( dir => $a )->unpublished_refs('origin')->{$card}, 'deleted',
        'the deletion is still to be published after the sync' );
};

done_testing;
