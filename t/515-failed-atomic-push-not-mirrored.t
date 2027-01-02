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
use TestKarr qw( run_karr run_karr_subproc );
require_git_c();

use File::Temp qw( tempdir );
use App::karr::Git;

# Ticket k515: `karr create` said "Created task 514", and minutes later the
# card was on no board -- not in the clone, not on the remote, not parked, and
# no command had said a word.
#
# The board push goes out with --atomic. It failed as a whole -- a second karr
# command of the same clone had pushed the activity log first -- and its
# answer named the card and the id counter as accepted. karr took that for
# "they are on the remote" and wrote them into the mirror
# (refs/karr-remote/*). The push was repeated for the log, without the card,
# which now equalled the mirror, and the command reported success. The next
# pull found the card on the board and in the mirror but in no fetch, which
# reads as "deleted on the remote", and deleted it.
#
# What an --atomic push that failed names as written is not in the mirror: the
# repeated push carries the card, and it is there when create says so.
#
# The answer is given by t/lib/AcceptedNotKept.pm in place of the first atomic
# push of a real karr process. It is the answer the traces of the incident
# fit, not a recording: git's own receive-pack refuses every ref of a failed
# atomic push, so no server in this suite gives it.
#
# The other side of the rule stays where it was: a push that is not atomic --
# ref by ref against a server without atomic pushes -- can land in part, and
# what its porcelain names as written is mirrored (k367). That is pinned by
# t/367-cli-nonatomic-partial-push-mirror.t, "a card refused by the update
# hook, next-id landed", against a real server.

sub _scene {
    my $work = tempdir( 'k515-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    system( 'git', 'init', '-q', '--bare', "$work/origin.git" ) == 0
        or die "cannot create origin";
    system("git clone -q '$work/origin.git' '$work/a' 2>/dev/null") == 0
        or die "cannot clone";
    system( 'git', '-C', "$work/a", 'config', 'user.email', 'dev@karr.test' ) == 0 or die;
    system( 'git', '-C', "$work/a", 'config', 'user.name',  'Dev' ) == 0 or die;
    for my $setup (
        [ 'init',   '--name', 'K515' ],
        [ 'create', 'seed one',   '--status', 'todo' ],
        [ 'create', 'seed two',   '--status', 'todo' ],
        [ 'create', 'seed three', '--status', 'todo' ],
    ) {
        my $r = run_karr( '.', '--dir', "$work/a", @$setup );
        die "setup 'karr @$setup' failed: $r->{stdout}$r->{stderr}" if $r->{exit};
    }
    return $work;
}

# bin/karr in a process of its own whose first atomic push gets the answer;
# $accepted says whether the refs it names as accepted are on the remote
# ('kept') or not ('lost').
sub _karr_answered {
    my ( $accepted, $dir, @argv ) = @_;
    # With what TestSandbox put there, as it asks for.
    local $ENV{PERL5OPT}           = join ' ', $ENV{PERL5OPT} // (), '-MAcceptedNotKept';
    local $ENV{KARR_TEST_ACCEPTED} = $accepted;
    return run_karr_subproc( '.', '--dir', $dir, @argv );
}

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

# How many entries the activity logs in $dir have about creating card $id.
sub _created {
    my ( $dir, $id ) = @_;
    my @refs = map { /(\S+)\s*\z/ ? $1 : () }
        `git -C '$dir' for-each-ref --format='%(refname)' refs/karr/log/`;
    return scalar grep { /"action":"create"/ && /"task_id":$id\b/ }
        map { split /\n/, _data( $dir, $_ ) } @refs;
}

sub _said {
    my ($r) = @_;
    return "stdout: $r->{stdout}\nstderr: $r->{stderr}";
}

my $NOT_THERE = qr/not on the remote|taken back|since this clone last synced/;

subtest 'a card a failed atomic push named as accepted goes out with the next attempt' => sub {
    my $work = _scene();
    my ( $a, $o ) = ( "$work/a", "$work/origin.git" );

    my $create = _karr_answered( 'lost', $a, 'create', 'the lost card', '--status', 'todo' );
    is( $create->{exit}, 0, 'create succeeds: the push is repeated and goes through' )
        or diag _said($create);
    my ($id) = $create->{stdout} =~ /^Created task (\d+): the lost card$/m;
    ok( defined $id, 'and says which card it created' ) or diag _said($create);
    $id //= 4;
    my $card = "refs/karr/tasks/$id/data";
    like( $create->{stderr}, qr/^Push retry 2 of 3/m, 'the first push failed and was repeated' )
        or diag _said($create);

    my $oid = _rev( $a, $card );
    isnt( $oid, '', "card $id is in the clone" );
    is( _rev( $o, $card ), $oid, "card $id is on the remote when create has said so" );
    is( _rev( $o, 'refs/karr/meta/next-id' ), _rev( $a, 'refs/karr/meta/next-id' ),
        'and so is the id counter' );
    is( _rev( $a, "refs/karr-remote/origin/tasks/$id/data" ), $oid,
        'the mirror holds the card as the remote does' );
    is( _created( $o, $id ), 1, 'the log of the remote has one entry about creating it' );

    # Any command that pulls. The incident's was an edit of another card, 51
    # seconds later and with nothing else running.
    my $next = run_karr( '.', '--dir', $a, 'edit', '1', '-a', 'a note' );
    is( $next->{exit}, 0, 'the next command in the clone succeeds' )
        or diag _said($next);

    is( _rev( $a, $card ), $oid, "card $id is still in the clone after the next pull" );
    is( _rev( $o, $card ), $oid, 'and on the remote' );
    my $shown = run_karr( '.', '--dir', $a, 'show', $id );
    is( $shown->{exit}, 0, "karr show $id finds it" ) or diag _said($shown);
};

# The mirror now says less than a remote that did apply part of the failed
# push. The card goes out once more, under the expectation that the remote
# does not have it, and git finds it up to date there: no refusal, no second
# card, no word to the user.
subtest 'a card the failed push did put on the remote is up to date on the next attempt' => sub {
    my $work = _scene();
    my ( $a, $o ) = ( "$work/a", "$work/origin.git" );

    my $create = _karr_answered( 'kept', $a, 'create', 'the kept card', '--status', 'todo' );
    is( $create->{exit}, 0, 'create succeeds' ) or diag _said($create);
    like( $create->{stdout}, qr/^Created task 4: the kept card$/m,
        'under the id it took first' ) or diag _said($create);
    like( $create->{stderr}, qr/^Push retry 2 of 3/m, 'the first push failed and was repeated' )
        or diag _said($create);
    unlike( $create->{stderr}, $NOT_THERE, 'and says nothing about a card that is not there' );

    my $card = 'refs/karr/tasks/4/data';
    my $oid = _rev( $a, $card );
    isnt( $oid, '', 'card 4 is in the clone' );
    is( _rev( $o, $card ), $oid, 'the remote holds it as the clone does' );
    is( _rev( $a, 'refs/karr-remote/origin/tasks/4/data' ), $oid,
        'and so does the mirror' );
    is( _rev( $a, 'refs/karr/tasks/5/data' ), '', 'no second card was created' );
    like( _data( $o, 'refs/karr/meta/next-id' ), qr/\A5\s*\z/, 'the id counter went up once' );
    is( _created( $o, 4 ), 1, 'the log of the remote has one entry about creating it' );
    is( _created( $a, 4 ), 1, 'and the log of the clone' );
    is_deeply( App::karr::Git->new( dir => $a )->unpublished_refs('origin'), {},
        'nothing is left unpublished' );

    my $next = run_karr( '.', '--dir', $a, 'edit', '1', '-a', 'a note' );
    is( $next->{exit}, 0, 'the next command in the clone succeeds' ) or diag _said($next);
    is( $next->{stderr}, '', 'without a word on STDERR' );
    is( _rev( $a, $card ), $oid, 'card 4 is where it was in the clone' );
    is( _rev( $o, $card ), $oid, 'and on the remote' );
};

# The same answer, asked of the push itself. push_updated is what a
# karr-foundation step claim is won on: a ref the failed atomic push named as
# written has not been.
#
# Last in the file: the helper is loaded into this process here, and answers
# its next atomic push.
subtest 'App::karr::Git->push: the failed atomic push has updated nothing' => sub {
    my $work = _scene();
    my ( $a, $o ) = ( "$work/a", "$work/origin.git" );
    my $made = run_karr( '.', '--dir', $a, 'create', 'not sent yet', '--status', 'todo', '--local-only' );
    is( $made->{exit}, 0, 'a card written to the clone alone' ) or diag _said($made);
    my $card = 'refs/karr/tasks/4/data';

    require AcceptedNotKept;
    my $git = App::karr::Git->new( dir => $a );
    ok( !$git->push('origin'), 'the push fails' );
    is( $git->push_failure->{class}, 'rejected', 'as a rejection' );
    ok( !$git->push_updated($card), 'the card it named as written was not updated' );
    ok( !$git->push_updated('refs/karr/meta/next-id'), 'nor the id counter' );
    is( _rev( $a, 'refs/karr-remote/origin/tasks/4/data' ), '', 'the mirror has no card 4' );
    is_deeply( [ sort grep { !m{/log/} } keys %{ $git->unpublished_refs('origin') } ],
        [ 'refs/karr/meta/next-id', $card ],
        'card and counter are still to be published' );

    ok( $git->push('origin'), 'the next push goes through' ) or diag $git->last_error;
    isnt( _rev( $a, $card ), '', 'the card is in the clone' );
    is( _rev( $o, $card ), _rev( $a, $card ), 'and on the remote' );
};

done_testing;
