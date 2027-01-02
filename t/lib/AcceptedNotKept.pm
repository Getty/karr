package AcceptedNotKept;
use strict;
use warnings;

# Loaded with -MAcceptedNotKept into a karr process to give its first board
# push the answer k515 was lost to: the push was sent with --atomic and failed
# as a whole -- another push had the activity log first -- yet the answer
# names the refs that were in nobody's way as accepted.
#
#   !  <oid>:refs/karr/log/...        [remote rejected] (cannot lock ref ...)
#   *  <oid>:refs/karr/tasks/N/data   [new reference]
#      <oid>:refs/karr/meta/next-id   <old>..<new>
#
# git's own receive-pack never answers like that: it reports every ref of a
# failed atomic push as refused. The remote of the incident did not run it,
# and what it said went to a STDERR nobody kept, so this answer is the one
# the traces of the incident fit, not a recording. It is given in place of the
# first `git push --atomic` of the process; every later git call runs.
#
#   KARR_TEST_ACCEPTED   'lost' (the default): nothing is sent, so none of the
#                        refs named as accepted is on the remote -- the
#                        incident.
#                        'kept': those refs are pushed first, so the answer is
#                        true of them and the push failed all the same -- a
#                        remote that applies part of an atomic push.
#
# Either way karr may not take the answer's word: what a failed atomic push
# names as written is not in the mirror afterwards.

use App::karr::Git;

my $orig = \&App::karr::Git::_run_git;
my $kept = ( $ENV{KARR_TEST_ACCEPTED} // 'lost' ) eq 'kept';
my $fired;

{
    no warnings 'redefine';
    *App::karr::Git::_run_git = sub {
        my ( $self, @args ) = @_;
        my @argv = grep { !ref } @args;
        return $orig->( $self, @args )
            if $fired
            || !( grep { $_ eq 'push' } @argv )
            || !( grep { $_ eq '--atomic' } @argv )
            || grep { $_ eq '--dry-run' } @argv;
        $fired = 1;

        my %expect = map { /\A--force-with-lease=([^:]+):(.*)\z/ ? ( $1 => $2 ) : () } @argv;
        my @specs  = grep { /\A[0-9a-f]*:refs\// } @argv;
        my ($remote) = grep { !/\A-/ && $_ ne 'push' && !/:refs\// } @argv;
        my ( @lines, @accepted );
        for my $spec (@specs) {
            my ( $oid, $ref ) = split /:/, $spec, 2;
            my $was = $expect{$ref} // '';
            if ( $ref =~ m{\Arefs/karr/log/} ) {
                push @lines, "!\t$spec\t[remote rejected] (cannot lock ref '$ref': "
                  . "is at " . ( '1' x 40 ) . " but expected " . ( length $was ? $was : '0' x 40 ) . ")";
                next;
            }
            push @accepted, $spec;
            push @lines, !length $was
                ? "*\t$spec\t[new reference]"
                : " \t$spec\t" . substr( $was, 0, 7 ) . '..' . substr( $oid, 0, 7 );
        }
        if ( $kept && @accepted ) {
            my $run = $orig->( $self, 'push', '--porcelain', $remote, map { "+$_" } @accepted );
            die "AcceptedNotKept: cannot put the accepted refs on the remote: $run->{err}\n"
                if $run->{failure} ne '' || $run->{status};
        }
        return {
            ok => 1, failure => '', status => 1 << 8, timeout => 0,
            out => join( "\n", "To $remote", @lines, 'Done', '' ),
            err => "error: failed to push some refs to '$remote'\n",
        };
    };
}

1;
