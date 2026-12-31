#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c short_deadline );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();

use Path::Tiny qw( path );
use TestClosures qw( closures_kill_perl );
use TestDenied qw( new_scene run no_atomic );
use App::karr::Git;

# Ticket k410: Git stores a ref's name as a path, so refs/karr/tasks/2 and
# refs/karr/tasks/2/data cannot both exist. With one on the remote and the
# other here the push is refused, and the next sync's pull cannot write the
# remote's. It said that another karr process or a leftover .lock file was the
# cause; it names the two refs now, and its advice ends the clash.

my $CARD = 'refs/karr/tasks/2/data';

sub git_ok {
    my ( $dir, @args ) = @_;
    is system( 'git', '-C', $dir, @args ), 0, "git $args[0]";
}

sub refs_in {
    my ($dir) = @_;
    return { map { $_ => 1 } App::karr::Git->new( dir => $dir )->list_refs('refs/karr/tasks/') };
}

# A ref on the origin whose name clashes with that of card 2, which exists only
# in the clone.
sub clash_scene {
    my ( $stray, $atomic ) = @_;
    my $s = new_scene( seed => 1 );
    no_atomic($s) unless $atomic;
    git_ok( $s->{origin}, 'update-ref', $stray, 'refs/karr/tasks/1/data' );
    is run( $s, qw( create Two --local-only ) )->{exit}, 0, 'card 2 exists only here';
    return $s;
}

sub names_the_clash {
    my ( $r, $stray ) = @_;
    is $r->{exit}, 1, 'the sync exits 1';
    like $r->{stderr}, qr/The remote 'origin' has \Q$stray\E, this clone has \Q$CARD\E\./,
        'it names the two refs';
    like $r->{stderr}, qr/'git push origin :REF'.*'git update-ref -d REF'/, 'says how to end it';
    unlike $r->{stderr}, qr/Another karr process|\.lock|Clear the lock/, 'and blames no lock';
    diag $r->{stderr} if $ENV{KARR_TEST_DIAG};
    return;
}

for my $native ( 0, 1 ) {
    my $route = $native ? 'native' : 'git CLI';
    for my $stray ( 'refs/karr/tasks/2', "$CARD/x" ) {
        for my $atomic ( $native ? 1 : ( 1, 0 ) ) {
            subtest "$route, $stray on the remote"
                . ( $atomic ? '' : ', no atomic pushes' ) => sub {
                plan skip_all => $TestClosures::NO_CLOSURES if $native && closures_kill_perl();
                local $ENV{KARR_NO_CLI_FALLBACK} = $native ? 1 : '';
                my $s = clash_scene( $stray, $atomic );

                my $r = run( $s, qw( sync --push ) );
                is $r->{exit}, 1, 'the push is refused';
                unlike $r->{stderr}, qr/Push retry/, 'and not tried again: it is final'
                    if $native;

                names_the_clash( run( $s, 'sync' ), $stray );
                ok refs_in( $s->{clone} )->{$CARD}, 'the card is still here';

                # The advice, one side per direction.
                if ( $stray eq 'refs/karr/tasks/2' ) {
                    git_ok( $s->{clone}, qw( push -q origin ), ":$stray" );
                    is run( $s, 'sync' )->{exit}, 0, 'with the ref on the remote deleted it syncs';
                    ok refs_in( $s->{origin} )->{$CARD}, 'and the card is on the origin';
                }
                else {
                    git_ok( $s->{clone}, qw( update-ref -d ), $CARD );
                    is run( $s, 'sync' )->{exit}, 0, 'with the ref here deleted it syncs';
                    ok refs_in( $s->{clone} )->{$stray}, "and this clone has the remote's";
                }
                is_deeply refs_in( $s->{origin} ), refs_in( $s->{clone} ), 'both sides agree';
            };
        }
    }
}

subtest 'one ref on the remote in the way of several here' => sub {
    my $s = new_scene( seed => 0 );
    is run( $s, 'create', $_, '--local-only' )->{exit}, 0, "card $_" for qw( One Two Three );
    my $id = 'refs/karr/meta/board-id';
    git_ok( $s->{origin}, 'update-ref', 'refs/karr/tasks', $id );
    my $r = run( $s, 'sync' );
    is $r->{exit}, 1, 'the sync exits 1';
    like $r->{stderr}, qr{has refs/karr/tasks, this clone has refs/karr/tasks/1/data and 2 more refs below the same name\.},
        'the first is named, the others are counted';
};

subtest 'a remote that replaced one name by the other is taken over' => sub {
    my $s = new_scene( seed => 2 );
    git_ok( $s->{origin}, 'update-ref', '-d', $CARD );
    git_ok( $s->{origin}, 'update-ref', 'refs/karr/tasks/2', 'refs/karr/tasks/1/data' );
    my $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'the first sync succeeds' or diag $r->{stderr};
    is_deeply refs_in( $s->{clone} ), refs_in( $s->{origin} ), "this clone has the remote's refs";
};

subtest 'a lock is still called a lock' => sub {
    local $App::karr::Git::CAS_DEADLINE = short_deadline();
    my $s    = new_scene( seed => 2 );
    git_ok( $s->{origin}, 'update-ref', $CARD, 'refs/karr/tasks/1/data' );
    my $lock = path("$s->{clone}/.git/$CARD.lock");
    $lock->parent->mkpath;
    $lock->spew('');

    my $r = run( $s, 'sync' );
    is $r->{exit}, 1, 'the sync exits 1';
    like $r->{stderr}, qr/of \Q$CARD\E\.\n.*a \.lock file under \.git\/refs\/ was left behind/,
        'with the lock as the cause';
    like $r->{stderr}, qr/Clear the lock/, 'and the advice for one';
    unlike $r->{stderr}, qr/Git cannot store both|update-ref/, 'and none about names';

    # The locked ref is the one that has to go for the remote's to be written.
    git_ok( $s->{origin}, 'update-ref', '-d', $CARD );
    git_ok( $s->{origin}, 'update-ref', 'refs/karr/tasks/2', 'refs/karr/tasks/1/data' );
    $r = run( $s, 'sync' );
    is $r->{exit}, 1, 'a locked deletion exits 1';
    like $r->{stderr}, qr/Clear the lock/, 'and is a lock as well';
    unlike $r->{stderr}, qr/update-ref/, 'not a clash';

    $lock->remove;
    is run( $s, 'sync' )->{exit}, 0, 'without the lock it syncs';
};

subtest 'libgit2: refs beneath the name are a refusal, not a race' => sub {
    my $beneath = "cannot lock ref '$CARD', there are refs beneath that folder";
    ok !App::karr::Git::_is_contended_push_reason($beneath), 'final';
    ok !App::karr::Git::_is_contended_push_reason('refname conflict'), "and so is git 2.51's";
    ok App::karr::Git::_is_contended_push_reason("cannot lock ref '$CARD': is at 1 but expected 2"),
        'a lost race stays one';
};

done_testing;
