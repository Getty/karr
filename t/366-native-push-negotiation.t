#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use Config ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
use TestClosures qw( require_native_transport );
require_git_c();
require_native_transport();    # k386: nothing here without libgit2's transport
use TestDenied qw( new_scene run run_subproc refs_dump );
use App::karr::Git;

# Ticket k366. The guarded board push on the native (libgit2) route -- taken
# when the git CLI cannot run, or KARR_NO_CLI_FALLBACK forbids it -- checked
# its expectations against a fetch it took right before the push, so a ref
# another clone moved on the remote between that fetch and the push was
# overwritten without a word. The check now runs inside the push, through
# Git::Native's negotiation callback, against what the remote advertises at
# that moment: the push is refused as stale, exactly like the CLI route's
# --force-with-lease, and nothing of it lands.
#
# The race is t/lib/RaceInNativePush.pm: clone b edits card 1 at the start of
# clone a's libgit2 push -- after everything karr looked at before pushing.

my $LIB = Cwd::abs_path('lib');
my $TL  = Cwd::abs_path('t/lib');
my $BIN = Cwd::abs_path('bin/karr');

# The scene of TestDenied (origin plus clone a with card 1 published) and a
# second clone b that has adopted the board.
sub two_clones {
    my $s = new_scene( seed => 1 );
    my $b = "$s->{work}/b";
    system("git clone -q '$s->{origin}' '$b' 2>/dev/null");
    system( 'git', '-C', $b, 'config', 'user.email', 'b@karr.test' );
    system( 'git', '-C', $b, 'config', 'user.name',  'agent-b' );
    system("cd '$b' && '$^X' -I'$LIB' '$BIN' sync >/dev/null 2>&1");
    return ( $s, $b );
}

sub race_in {
    my ($b) = @_;
    return "cd '$b' && env -u KARR_TEST_RACE PERL5OPT=-MTestSandbox '$^X' -I'$LIB' '$BIN' edit 1 --title 'from b' >/dev/null";
}

sub title { App::karr::Git->new( dir => $_[0] )->load_task_ref(1)->title }

subtest 'App::karr::Git->push: a ref moved during the push is stale, nothing lands' => sub {
    my ( $s, $b ) = two_clones();
    is run( $s, 'edit', '1', '--title', 'from a', '--local-only' )->{exit}, 0,
        'clone a edits card 1 in this clone only (precondition)';

    my $git = App::karr::Git->new( dir => $s->{clone} );
    my $ok = do {
        local $ENV{KARR_NO_CLI_FALLBACK} = 1;
        local $ENV{KARR_TEST_RACE}       = race_in($b);
        require RaceInNativePush;
        $git->push('origin');
    };

    is title($b), 'from b', 'the race ran: clone b published its edit (precondition)';
    ok !$ok, 'the push fails';
    is_deeply $git->push_stale, ['refs/karr/tasks/1/data'], 'push_stale names card 1';
    is_deeply $git->push_rejections, [], 'it is no rejection';
    is +( $git->push_failure || {} )->{class}, 'stale', 'push_failure says stale'
        or diag explain $git->push_failure;
    like $git->last_error, qr/changed tasks\/1\/data since this clone last synced/,
        'last_error is the stale wording';
    is title( $s->{origin} ), 'from b', "the remote keeps clone b's edit";
    is refs_dump( $s->{origin}, 'refs/karr' ), refs_dump( $b, 'refs/karr' ),
        "nothing of clone a's push landed, its activity log entry included";
};

subtest 'karr edit on the native route: refused as stale, the remote keeps the other edit' => sub {
    my ( $s, $b ) = two_clones();
    my $r = do {
        local $ENV{KARR_NO_CLI_FALLBACK} = 1;
        local $ENV{KARR_TEST_RACE}       = race_in($b);
        local $ENV{PERL5LIB} = join $Config::Config{path_sep}, $LIB, $TL,
            grep { defined && length } $ENV{PERL5LIB};
        local $ENV{PERL5OPT} = join ' ', grep { defined && length } $ENV{PERL5OPT}, '-MRaceInNativePush';
        run_subproc( $s, 'edit', '1', '--title', 'from a' );    # PERL5OPT
    };
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is title($b), 'from b', 'the race ran (precondition)';
    is $r->{exit}, 1, 'karr edit ends with exit 1';
    like $r->{stderr}, qr/^task 1 changed on the remote while this command ran\.$/m,
        'with the stale refusal the CLI route gives';
    is title( $s->{origin} ), 'from b', "the remote keeps clone b's edit";
    is title( $s->{clone} ), 'from b', "clone a now holds the remote's version";
};

done_testing;
