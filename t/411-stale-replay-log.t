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

use JSON::MaybeXS ();
use TestDenied qw( new_scene run no_atomic race_in_next_push raced );
use App::karr::Git;

# Ticket k411: pick and create run again when their push lost a race. The first
# run's writes are taken back, its log entry with them, so the run that is
# published has to log for itself -- also when it ends at the same card, which
# the guard against logging one write twice took for already logged.

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

# "action id" of every log entry of one mail address, in order.
sub logged {
    my ( $dir, $email ) = @_;
    $email =~ s/\@/%40/;
    my $in = git_at($dir)->read_ref("refs/karr/log/user/$email") // '';
    return [ map { my $e = JSON::MaybeXS::decode_json($_); "$e->{action} $e->{task_id}" }
        split /\n/, $in ];
}

my @SEED = ( 'create 1', 'create 2', 'move 1', 'move 2' );

for my $atomic ( 1, 0 ) {
    my $push = $atomic ? 'atomic push' : 'push that is not atomic';

    # name, the other clone's change, the command, the log of agent a after the
    # seed, the claims on cards 1 and 2, and whether the command runs again.
    for my $case (
        [ 'pick, card 1 edited elsewhere: the same card again',
            [qw( edit 1 --title from-b )], [qw( pick --claim alice )],
            ['pick 1'], [ 'alice', undef ], 1 ],
        [ 'pick --move, card 1 edited elsewhere: the same card again',
            [qw( edit 1 --title from-b )], [qw( pick --claim alice --move in-progress )],
            ['pick 1'], [ 'alice', undef ], 1 ],
        [ 'pick, card 1 picked elsewhere: another card',
            [qw( pick --claim bob )], [qw( pick --claim alice )],
            ['pick 2'], [ 'bob', 'alice' ], 1 ],
        # Two clones of one user write the same log ref. Without atomic pushes
        # the card lands and only the log is joined; nothing runs again.
        [ 'pick, a race on the log alone',
            [ { email => 'a@karr.test' }, qw( edit 2 --title from-b ) ],
            [qw( pick --claim alice )],
            [ 'edit 2', 'pick 1' ], [ 'alice', undef ], $atomic ],
        [ 'create, card 3 created elsewhere',
            [qw( create from-b )], [qw( create from-a )],
            ['create 4'], [ undef, undef ], 1 ],
        [ 'create, a race on the log alone',
            [ { email => 'a@karr.test' }, qw( edit 2 --title from-b ) ],
            [qw( create from-a )],
            [ 'edit 2', $atomic ? 'create 4' : 'create 3' ], [ undef, undef ], $atomic ],
    ) {
        my ( $name, $race, $argv, $log, $claims, $again ) = @$case;
        subtest "$name ($push)" => sub {
            my $s = new_scene( seed => 2 );
            for my $id ( 1, 2 ) {
                is run( $s, 'move', $id, 'todo' )->{exit}, 0, "card $id is up for picking";
            }
            no_atomic($s) unless $atomic;
            race_in_next_push( $s, @$race );

            my $r = run( $s, @$argv );
            diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

            ok raced($s), 'the race ran (precondition)';
            is scalar( () = $r->{stderr} =~ /running it again on top of that/g ),
                $again ? 1 : 0, ( $again ? 'the command ran again' : 'nothing ran again' )
                . ' (precondition)';
            is $r->{exit}, 0, "karr $argv->[0] succeeds" or diag $r->{stderr};
            for my $where (qw( origin clone )) {
                my $git = git_at( $s->{$where} );
                is_deeply [ map { $git->load_task_ref($_)->claimed_by } 1, 2 ], $claims,
                    "$where: the claims";
                is_deeply logged( $s->{$where}, 'a@karr.test' ), [ @SEED, @$log ],
                    "$where: one log entry, for the card that was published";
            }
        };
    }
}

done_testing;
