#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c git_at_least );
require_git_c();
use TestKarr qw( run_karr );
use Cwd qw( abs_path getcwd );
use File::Temp qw( tempdir );
use Path::Tiny qw( path );

# k369: on 2026-12-12 card k364 ('probe', body 'x', log actor 'unknown') landed
# on karr's own board. A repro ran bin/karr with a temporary HOME but without
# pointing it at its scratch clone, so it worked in the directory it was
# started from -- a linked worktree of this checkout, whose refs/karr/* is the
# real board -- and pushed the card to the real origin.
#
# TestKarr now refuses to open the repository a test run started in (the
# distribution's checkout), worktrees of it included, in-process and in the
# KARR_TEST_SUBPROC child alike. Proving that without going near the real
# board takes a stand-in: a scratch "checkout" with a board, in which a helper
# perl starts, loads TestKarr, and makes the incident's mistakes through
# run_karr. Without the guard each of them writes a card onto the stand-in's
# board; with it each is refused and the stand-in's refs stay byte-identical.

my $work = tempdir( CLEANUP => 1 );
my $co   = "$work/checkout";
my $wt   = "$work/checkout-wt";
my $else = "$work/elsewhere";

sub git_ok { return system( 'git', @_ ) == 0 }

for my $repo ( $co, $else ) {
    git_ok( 'init', '-q', $repo ) or BAIL_OUT("git init $repo failed");
    git_ok( '-C', $repo, 'config', 'user.email', 'dev@karr.test' ) or BAIL_OUT('git config failed');
    git_ok( '-C', $repo, 'config', 'user.name', 'dev' ) or BAIL_OUT('git config failed');
    git_ok( '-C', $repo, 'commit', '-q', '--allow-empty', '-m', 'init' ) or BAIL_OUT('git commit failed');
    is run_karr( $repo, 'init' )->{exit}, 0, "a board in $repo";
}
mkdir "$co/scratch" or BAIL_OUT("mkdir: $!");   # inside the checkout, not a repository
my $have_wt = git_at_least( 2, 5 )
    && git_ok( '-C', $co, 'worktree', 'add', '-q', '--detach', $wt );

sub board_refs {
    my $out = `git -C '$co' for-each-ref --format='%(refname) %(objectname)' refs/karr refs/karr-local`;
    return $out;
}
my $before = board_refs();
like $before, qr{^refs/karr/config }m, 'the stand-in checkout has a board (precondition)';

my $root = abs_path('.');
my $LIB  = "$root/lib";
my $TLIB = "$root/t/lib";

# A helper perl started in $cwd, as a test file is started in the checkout:
# it loads TestKarr there and runs `karr create probe --body x` in $target.
# The protected set it inherited from this process (the real checkout) is
# dropped, so the helper computes its own from where it starts.
# It goes to the child as a file, never through -e: on MSWin32 perl joins a
# list-form pipe open into one command line for cmd.exe, which drops what
# follows a newline (k358).
my $code = <<'PERL';
use strict; use warnings;
BEGIN { open STDERR, '>&', \*STDOUT or die "dup: $!" }
use TestKarr qw( run_karr );
my $r = run_karr( $ARGV[0], 'create', 'probe', '--body', 'x' );
print "exit=$r->{exit}\n", $r->{stdout}, $r->{stderr};
PERL
my $code_file = "$work/helper.pl";
path($code_file)->spew_utf8($code);

sub helper {
    my ( $cwd, $target, %opt ) = @_;
    my $old = getcwd();
    chdir $cwd or die "chdir $cwd: $!";
    delete local $ENV{KARR_TEST_PROTECTED_GITDIRS};
    local $ENV{KARR_TEST_SUBPROC} = $opt{subproc} ? 1 : 0;
    open my $fh, '-|', $^X, "-I$LIB", "-I$TLIB", $code_file, $target
        or die "start helper: $!";
    my $out = do { local $/; <$fh> } // '';
    close $fh;
    chdir $old or die "chdir $old: $!";
    my ($exit) = $out =~ /^exit=(\d+)$/m;
    return ( $exit, $out );
}

for my $mode ( [ 'in-process', 0 ], [ 'subprocess', 1 ] ) {
    my ( $label, $subproc ) = @$mode;

    my @cases = (
        [ 'the checkout itself (run_karr ".")',                      '.' ],
        [ 'a relative non-repository directory inside the checkout', 'scratch' ],
        [ 'an absolute non-repository directory inside the checkout', "$co/scratch" ],
    );
    push @cases, [ 'a linked worktree of the checkout (shared refs)', $wt ] if $have_wt;

    for my $case (@cases) {
        my ( $name, $target ) = @$case;
        subtest "$label: $name is refused" => sub {
            my ( $exit, $out ) = helper( $co, $target, subproc => $subproc );
            ok defined $exit && $exit != 0, 'karr does not succeed'
                or diag $out;
            like $out, qr/TestSandbox \(k369\): refusing to open the repository/,
                'the refusal names the guard';
            unlike $out, qr/Created task/, 'no card was created';
            is board_refs(), $before, "the checkout's refs/karr* are byte-identical";
        };
    }

    subtest "$label: a scratch repository elsewhere still works" => sub {
        my ( $exit, $out ) = helper( $co, $else, subproc => $subproc );
        is $exit, 0, 'karr create succeeds there' or diag $out;
        like $out, qr/^Created task \d+: probe$/m, 'the card is created there';
        is board_refs(), $before, "the checkout's refs/karr* are untouched";
    };
}

diag 'git worktree unavailable: the linked-worktree cases did not run'
    unless $have_wt;

done_testing;
