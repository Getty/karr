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

use Path::Tiny qw( path );
use TestDenied qw( new_scene run karr_config origin_has_refs closed_port_url );
use App::karr::CloneState;
use App::karr::Git;

# Ticket k537. What this clone remembers about its last failed push -- the
# failure (karr.lastPushFailure, ...Reason, ...At) and whether a push ended
# without an answer (karr.lastPushAnswered) -- is one record per clone, and
# it is about the changes the lasting warning names: what the clone holds
# under refs/karr/* and refs/karr-foundation/* and has not seen on the
# remote. Every push that landed lifted it, and `karr set-refs` pushes a ref
# outside both:
#
#   a deletion lands on the remote and the reply is lost
#   karr list      -> changes that may not be on the remote: #1 (deleted)
#   karr set-refs  -> lands
#   karr list      -> changes still not on the remote: #1 (deleted)
#
# "still not on the remote" is false there: the card is gone on the remote,
# and the push that said nothing about it is as unanswered as before. After a
# push the remote refused, the same set-refs took "Last push: rejected by the
# remote" off the warning.
#
# A push that lands lifts the record for what it carried. A push that carried
# only part of what this clone publishes -- a helper ref is none of what the
# record is about -- leaves it while something the record is about is still
# unpublished. A board push carries all of it and lifts it as before
# (t/529-answered-push-wording.t). Throwaway repositories only.

my $CS = 'App::karr::CloneState';

my $CARD1  = 'refs/karr/tasks/1/data';
my $HELPER = 'refs/probe/k537';

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

sub hook {
    my ( $file, $body ) = @_;
    path($file)->spew_raw("#!/bin/sh\n$body\n");
    chmod 0755, "$file" or die "chmod $file: $!";
    return;
}

sub git_at_least {
    my ( $major, $minor ) = @_;
    my ( $have_major, $have_minor ) = `git --version` =~ /(\d+)\.(\d+)/ or return 0;
    return $have_major > $major || ( $have_major == $major && $have_minor >= $minor ) ? 1 : 0;
}

# The remote takes the write of a card, and then itself and the reply away:
# the repository is moved aside once the transaction is committed and
# receive-pack killed, so this push gets no answer and the attempts after it
# reach nothing.
sub lose_the_reply_and_the_remote {
    my ($s) = @_;
    hook( "$s->{origin}/hooks/reference-transaction", <<"HOOK" );
[ "\$1" = committed ] || exit 0
grep -q ' refs/karr/tasks/' || exit 0
mv '$s->{origin}' '$s->{origin}.gone'
kill -KILL "\$PPID"
HOOK
    return;
}

sub remote_is_back {
    my ($s) = @_;
    rename "$s->{origin}.gone", $s->{origin} or die "the remote was not moved aside: $!";
    unlink "$s->{origin}/hooks/reference-transaction" or die "unlink the hook: $!";
    return;
}

# The line of the lasting warning about unpublished changes, or ''.
sub changes_line {
    my ($r) = @_;
    return ( grep { /\Akarr: changes / } split /\n/, $r->{stderr} )[0] // '';
}

# ---------------------------------------------------------------------------
# The scene of the card: a push without an answer, then a set-refs that lands
# ---------------------------------------------------------------------------

subtest 'a set-refs that lands leaves the doubt about the board where it was' => sub {
    plan skip_all => 'the reference-transaction hook needs git 2.28' unless git_at_least( 2, 28 );
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 1 );
    lose_the_reply_and_the_remote($s);

    my $r = run( $s, 'delete', '1', '--yes' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    remote_is_back($s);

    is $r->{exit}, 1, 'the delete ends with exit 1: nothing told this clone that it landed';
    ok !origin_has_refs( $s->{origin}, 'refs/karr/tasks/1' ),
        'the card is gone on the remote: the push landed (the scenario)';
    is karr_config($s)->{'karr.lastpushanswered'}, 'no', 'a push without an answer is on record';

    $r = run( $s, 'list' );
    like changes_line($r), qr/\Akarr: changes that may not be on the remote 'origin': #1 \(deleted\)/,
        'the lasting warning says "may not be on the remote" (precondition)';

    $r = run( $s, 'set-refs', $HELPER, 'hi' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    is $r->{exit}, 0, 'karr set-refs succeeds';
    like $r->{stderr}, qr/^Stored \Q$HELPER\E$/m, 'and says so';
    ok origin_has_refs( $s->{origin}, $HELPER ), 'the helper ref is on the remote';

    my $c = karr_config($s);
    is $c->{'karr.lastpushanswered'}, 'no', 'the push without an answer is still on record'
        or diag explain $c;
    ok defined $c->{'karr.lastpushfailure'}, 'and so is the failure';

    $r = run( $s, 'list' );
    like changes_line($r), qr/\Akarr: changes that may not be on the remote 'origin': #1 \(deleted\)/,
        'the lasting warning still says "may not be on the remote"';
    unlike $r->{stderr}, qr/still not on the remote/,
        'nothing says "still not on the remote", which the deletion is';

    # What the record is about: a board push that lands lifts it.
    $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'karr sync succeeds' or diag "stderr: $r->{stderr}";
    ok !( grep { /\Akarr\.lastpush/ } keys %{ karr_config($s) } ), 'and lifts the record';
    $r = run( $s, 'list' );
    is changes_line($r), '', 'no lasting warning afterwards';
};

# ---------------------------------------------------------------------------
# The other half of the record: the failure the remote answered
# ---------------------------------------------------------------------------

subtest 'a set-refs that lands leaves the last failure of the board where it was' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 1 );
    # The remote refuses the board and takes everything else.
    hook( "$s->{origin}/hooks/pre-receive",
        "while read old new ref; do\n"
      . "  case \"\$ref\" in refs/karr/*) echo 'k537: not the board' >&2; exit 1;; esac\n"
      . "done\nexit 0" );

    my $r = run( $s, 'edit', '1', '-a', 'a note' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    is $r->{exit}, 1, 'the edit ends with exit 1';
    is karr_config($s)->{'karr.lastpushfailure'}, 'rejected', 'the rejection is on record';

    my $line = qr/\Akarr: changes still not on the remote 'origin': #1, log\. Last push: rejected by the remote \(/;
    $r = run( $s, 'list' );
    like changes_line($r), $line, 'the lasting warning names the rejection (precondition)';

    $r = run( $s, 'set-refs', $HELPER, 'hi' );
    is $r->{exit}, 0, 'karr set-refs succeeds' or diag "stderr: $r->{stderr}";
    ok origin_has_refs( $s->{origin}, $HELPER ), 'the helper ref is on the remote';

    is karr_config($s)->{'karr.lastpushfailure'}, 'rejected', 'the rejection is still on record';
    $r = run( $s, 'list' );
    like changes_line($r), $line, 'and the lasting warning still names it';
};

# ---------------------------------------------------------------------------
# The rule, on the record itself
# ---------------------------------------------------------------------------

subtest 'a push of part of what the clone publishes lifts the record only with nothing left' => sub {
    my $s     = new_scene( seed => 1 );
    my $state = $CS->for_git( git_at( $s->{clone} ) );
    my $keys  = sub { scalar grep { /\Akarr\.lastpush/ } keys %{ karr_config($s) } };

    # Something this clone has not seen on the remote.
    system( 'git', '-C', $s->{clone}, 'update-ref', 'refs/karr/meta/k537-probe',
        'refs/karr/config' ) == 0 or die 'git update-ref';
    $state->note_push_failure( { class => 'other', reason => 'gone', answered => 0 } );
    ok $state->unanswered_recorded, 'a push without an answer is on record';

    $state->note_push_landed( sent => 1, part => 1 );
    ok $state->unanswered_recorded, 'a push of something else that lands does not lift it';
    is $keys->(), 4, 'the record is whole';

    $state->note_push_landed( sent => 1 );
    is $keys->(), 0, 'a push of all of it does, as before';

    # Nothing left that the record could be about: it is only in the way.
    $state->note_push_failure( { class => 'other', reason => 'gone', answered => 0 } );
    system( 'git', '-C', $s->{clone}, 'update-ref', '-d', 'refs/karr/meta/k537-probe' ) == 0
        or die 'git update-ref -d';
    is_deeply [ $state->unpublished ], [], 'nothing is unpublished';
    $state->note_push_landed( sent => 1, part => 1 );
    is $keys->(), 0, 'with nothing unpublished the push of something else lifts it too';

    # What a push that sent something proves is not about the record.
    system( 'git', '-C', $s->{clone}, 'update-ref', 'refs/karr/meta/k537-probe',
        'refs/karr/config' ) == 0 or die 'git update-ref';
    $state->learn_denied( { class => 'denied', reason => 'no key', answered => 1 } );
    is $state->read_only->{mode}, 'denied', 'a denied clone';
    ok $state->note_push_landed( sent => 1, part => 1 ), 'a push of something else that sent lifts the denial';
    is $state->read_only->{mode}, 'off', 'the clone may write again';
};

# ---------------------------------------------------------------------------
# What k537 left as it was: a set-refs push that fails is not on the record
# ---------------------------------------------------------------------------

subtest 'a set-refs that fails is reported by itself and not recorded' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 1 );
    # A push URL nothing listens on.
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', closed_port_url() ) == 0
        or die 'git remote set-url --push';

    my $r = run( $s, 'set-refs', $HELPER, 'hi' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    is $r->{exit}, 1, 'karr set-refs ends with exit 1';
    like $r->{stderr}, qr/^Failed to push \Q$HELPER\E\b/m, 'and reports the failure itself';
    ok !( grep { /\Akarr\.lastpush/ } keys %{ karr_config($s) } ),
        'nothing is recorded: the record is about the board, and the helper ref is not in its list';
    $r = run( $s, 'list' );
    is changes_line($r), '', 'no lasting warning follows';
};

done_testing;
