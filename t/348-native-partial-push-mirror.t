#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
use TestClosures qw( require_native_transport );
require_git_c();
require_native_transport();    # k386: nothing here without libgit2's transport
use TestDenied qw( new_scene run allow karr_config can_deny );
use App::karr::Git;

# Ticket k348: the native (libgit2) guarded board push is not atomic -- it
# sends ref by ref. With only refs/karr/tasks/ unwritable on a local remote,
# next-id and the activity log entry of a `karr create` land and the card ref
# does not. The refs that landed are on the remote; the remote-tracking mirror
# (refs/karr-remote/origin/*) has to say so, or the report names them as "not
# on the remote" and the next guarded push sends them again under an
# expectation the remote no longer meets. Only the refused card stays
# unpublished, and a later `karr sync` publishes exactly that.

plan skip_all => 'running as root or on MSWin32: the bare repository cannot be made read-only'
    unless can_deny();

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

my $s = new_scene( seed => 1 );
my ( $o, $c ) = @{$s}{qw( origin clone )};
system( 'chmod', '-R', 'a-w', "$o/refs/karr/tasks" );

my $r = do {
    local $ENV{KARR_NO_CLI_FALLBACK} = 1;
    run( $s, 'create', 'probe' );
};
diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

subtest 'the scenario is the partial landing' => sub {
    is $r->{exit}, 1, 'karr create ends with exit 1';
    is rev( $o, 'refs/karr/meta/next-id' ), rev( $c, 'refs/karr/meta/next-id' ),
        'next-id reached the origin';
    is_deeply log_refs($o), log_refs($c), 'the activity log reached the origin';
    is rev( $o, 'refs/karr/tasks/2/data' ), '', 'the card did not';
};

subtest 'the refs that landed are mirrored, the refused one is not' => sub {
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
};

subtest 'the report names only the refused card as not on the remote' => sub {
    like $r->{stderr}, qr/^Saved in this clone, not on the remote: #2\. /m,
        'the saved-here line names #2 alone';
    unlike $r->{stderr}, qr/not on the remote: [^\n]*(?:log|next-id)/,
        'it does not name log or next-id, which the remote holds';
    my $cfg = karr_config($s);
    ok !scalar( grep { /^karr\.readonly/ } keys %$cfg ), 'the clone stays writable'
        or diag explain $cfg;
};

subtest 'once the remote takes the card, sync publishes it' => sub {
    allow($s);
    my $sync = do {
        local $ENV{KARR_NO_CLI_FALLBACK} = 1;
        run( $s, 'sync' );
    };
    is $sync->{exit}, 0, 'karr sync succeeds' or diag $sync->{stderr};
    is rev( $o, 'refs/karr/tasks/2/data' ), rev( $c, 'refs/karr/tasks/2/data' ),
        'the card is on the origin';
    is rev( $o, 'refs/karr/meta/next-id' ), rev( $c, 'refs/karr/meta/next-id' ),
        'next-id still agrees';
    my $unpublished = App::karr::Git->new( dir => $c )->unpublished_refs('origin');
    is_deeply $unpublished, {}, 'nothing is left unpublished';
};

done_testing;
