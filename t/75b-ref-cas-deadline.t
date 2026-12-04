#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use Time::HiRes ();

use App::karr::Git;

# The retry budget of a contended ref write is time, not a count: a writer
# that holds a ref's lock on a loaded host can be descheduled for tens of
# milliseconds, and a fixed number of short attempts then runs out while the
# ref is not wedged at all. These tests slow every attempt down by hand, so
# they do not depend on the host being busy.

sub init_repo {
    my $repo = tempdir( CLEANUP => 1 );
    system( 'git', 'init', '-q', $repo ) == 0 or BAIL_OUT('git init failed');
    return $repo;
}

subtest 'slow attempts that lose the race still succeed within the deadline' => sub {
    my $git   = App::karr::Git->new( dir => init_repo() );
    my $tries = 0;
    # This is about count versus time, not about the default: a deadline it
    # cannot reach keeps a loaded host from flaking it.
    local $App::karr::Git::CAS_DEADLINE = 60;
    my $got   = eval {
        $git->retry_contended( 'a slow thing', sub {
            $tries++;
            Time::HiRes::sleep(0.02);    # a descheduled writer
            return $tries >= 40 ? 'done' : ();
        } );
    };
    is $got, 'done', '40 slow lost races in a row still end in a commit'
        or diag $@;
    is $tries, 40, 'it kept trying past 32 attempts';
};

cmp_ok $App::karr::Git::CAS_DEADLINE, '>=', 2,
    'the default deadline is a few seconds';

subtest 'a ref that never frees up gives up inside the deadline' => sub {
    my $git = App::karr::Git->new( dir => init_repo() );
    local $App::karr::Git::CAS_DEADLINE = 0.5;
    my $tries = 0;
    my $t0    = Time::HiRes::time();
    my $ok    = eval {
        $git->retry_contended( 'a wedged thing', sub { $tries++; return () } );
        1;
    };
    my $took = Time::HiRes::time() - $t0;
    ok !$ok, 'it dies';
    like $@, qr/gave up updating a wedged thing after \d+ attempts/,
        'with the gave-up message';
    cmp_ok $took, '>=', 0.4, 'not before the deadline';
    cmp_ok $took, '<', 2, 'and not long after it';
};

subtest 'a real lock file on the ref wedges the write, and it gives up in time' => sub {
    my $repo = init_repo();
    my $git  = App::karr::Git->new( dir => $repo );
    my $ref  = 'refs/karr/meta/test-wedge';
    $git->write_ref( $ref, 'one' );
    path( $repo, '.git', "$ref.lock" )->spew('held');

    local $App::karr::Git::CAS_DEADLINE = 0.5;
    my $t0   = Time::HiRes::time();
    my $ok   = eval { $git->write_ref( $ref, 'two' ); 1 };
    my $took = Time::HiRes::time() - $t0;
    ok !$ok, 'the write dies while the lock never goes away';
    like $@, qr/gave up/, 'with the gave-up message';
    cmp_ok $took, '<', 3, 'within seconds';
};

done_testing;
