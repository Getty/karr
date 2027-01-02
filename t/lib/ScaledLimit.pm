package ScaledLimit;
use strict;
use warnings;

# k473: a subtest that lets max_runtime run out on an agent has two clocks
# against each other: the runner's, and the time the agent command needs to
# reach the point the subtest is about (a pid file, a trap, closed streams). A
# fixed limit of a second is lost on a slow host, and the runner's clock starts
# at the fork, so the test cannot wait for the agent first.
#
# So the agent says when it got there, and the limit grows until it does:
#
#     my $run = scaled_limit( 1, sub {
#         my ($limit) = @_;
#         my $repo = ...;                       # a fresh one for every try
#         $f->_run_command( $repo, { max_runtime => $limit }, $cmd );
#         return { ready => $repo->child('marker')->exists, ... };
#     } );
#     ok $run->{ready}, ...;
#
# The first try uses the limit given, so a machine that is fast enough runs
# exactly what it ran before. Each further try doubles it. The hash of the last
# try comes back; when even the ceiling was too short its `ready` is false and
# the caller's assertion on it fails. Nothing else about a try is retried: what
# the subtest asserts about the product is asserted on that one run.

use Exporter qw( import );

our @EXPORT_OK = qw( scaled_limit );

my $CEILING = 16;    # seconds

sub scaled_limit {
    my ( $limit, $try ) = @_;
    while (1) {
        my $run = $try->($limit);
        return $run if $run->{ready} || $limit * 2 > $CEILING;
        Test::More::note("the agent was not there within ${limit}s, trying twice that");
        $limit *= 2;
    }
}

1;
