#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestKarr qw( run_karr );
use Cwd qw( abs_path getcwd );
use File::Temp qw( tempdir );
use IPC::Open3 qw( open3 );
use Symbol qw( gensym );

# k370 (follow-up of k369): TestSandbox refuses to let karr open the repository
# a test run started in, but it only reached karr runs started through
# TestKarr. About seventy test files start a bare `perl bin/karr` (open3,
# system, backticks) and loaded no guard in that child. Loading TestEnv --
# which TestGit and TestKarr already do -- now exports it in PERL5OPT and PERL5LIB,
# so a bare child loads it as well.
#
# Proving that without going near the real board takes the same stand-in as
# t/369: a scratch "checkout" with a board, in which a helper perl starts,
# loads TestGit the way a test file does, and starts bare bin/karr children
# aimed at it. Without the guard each of them writes a card onto the
# stand-in's board; with it each is refused and the stand-in's refs stay
# byte-identical. The real checkout is never a target here.

my $root = abs_path('.');
my $LIB  = "$root/lib";
my $TLIB = "$root/t/lib";
my $BIN  = "$root/bin/karr";

my $work = tempdir( CLEANUP => 1 );
my $co   = "$work/checkout";
my $else = "$work/elsewhere";

sub git_ok { return system( 'git', @_ ) == 0 }

for my $repo ( $co, $else ) {
    git_ok( 'init', '-q', $repo ) or BAIL_OUT("git init $repo failed");
    git_ok( '-C', $repo, 'config', 'user.email', 'dev@karr.test' ) or BAIL_OUT('git config failed');
    git_ok( '-C', $repo, 'config', 'user.name', 'dev' ) or BAIL_OUT('git config failed');
    git_ok( '-C', $repo, 'commit', '-q', '--allow-empty', '-m', 'init' ) or BAIL_OUT('git commit failed');
    is run_karr( $repo, 'init' )->{exit}, 0, "a board in $repo";
}
mkdir "$co/scratch" or BAIL_OUT("mkdir: $!");    # inside the checkout, not a repository

sub board_refs {
    return scalar `git -C '$co' for-each-ref --format='%(refname) %(objectname)' refs/karr refs/karr-local`;
}
my $before = board_refs();
like $before, qr{^refs/karr/config }m, 'the stand-in checkout has a board (precondition)';

# The helper is a test file in miniature: it loads TestGit, then starts bin/karr
# the three ways the test files do -- open3 with a list, backticks through the
# shell, and system -- each in the directory named by argv.
my $helper = <<'PERL';
use strict; use warnings;
use TestGit;
use IPC::Open3 qw( open3 );
use Symbol qw( gensym );
my ( $how, $lib, $bin, $dir ) = @ARGV;
chdir '.' or die;
my @cmd = ( $^X, "-I$lib", $bin, '--dir', $dir, 'create', 'probe', '--body', 'x' );
# This file is not under t/, so TestShell leaves its command lines to the
# platform's shell, and cmd.exe knows no single quotes.
my $q = $^O eq 'MSWin32' ? '"' : "'";
my $line = "$q$^X$q -I$q$lib$q $q$bin$q --dir $q$dir$q create probe --body x 2>&1";
my $out;
if ( $how eq 'open3' ) {
    # One pipe for both: draining stderr second can hang on MSWin32.
    my $pid = open3( undef, my $o, undef, @cmd );
    $out = do { local $/; <$o> } // '';
    waitpid $pid, 0;
}
elsif ( $how eq 'backticks' ) {
    $out = `$line`;
}
else {
    $out = '';
    open my $fh, '-|', $line or die $!;
    $out = do { local $/; <$fh> };
    close $fh;
}
print $out;
PERL
# As a file, never through -e: MSWin32 mangles the quotes of a multi-line one.
my $helper_file = "$work/helper.pl";
open my $hfh, '>', $helper_file or die "open $helper_file: $!";
print {$hfh} $helper;
close $hfh or die "close $helper_file: $!";

sub run_helper {
    my ( $how, $target ) = @_;
    my $old = getcwd();
    chdir $co or die "chdir $co: $!";
    # What the helper inherits of this process's guard is dropped, so it works
    # out its own from where it starts, as a test file started in a checkout.
    delete local $ENV{KARR_TEST_PROTECTED_GITDIRS};
    my $err = gensym;
    my $pid = open3( undef, my $o, $err, $^X, "-I$LIB", "-I$TLIB", $helper_file,
        $how, $LIB, $BIN, $target );
    my $out = do { local $/; <$o> } // '';
    $out .= do { local $/; <$err> } // '';
    waitpid $pid, 0;
    chdir $old or die "chdir $old: $!";
    # CRLF from a child on MSWin32. More than one CR: the helper prints what it
    # read from its own child, CR and all, through a layer that adds another.
    $out =~ s/\r+\n/\n/g;
    return $out;
}

# Each way of starting a child once on the checkout itself; the directory that
# is not a repository (discovery would walk up into the checkout) once more.
my @cases = (
    [ 'open3',     'the checkout itself',                            '.' ],
    [ 'open3',     'a non-repository directory inside the checkout', "$co/scratch" ],
    [ 'backticks', 'the checkout itself',                            '.' ],
    [ 'pipe',      'the checkout itself',                            '.' ],
);
for my $case (@cases) {
    my ( $how, $name, $target ) = @$case;
    subtest "$how: a bare bin/karr child aimed at $name is refused" => sub {
        my $out = run_helper( $how, $target );
        like $out, qr/TestSandbox \(k369\): refusing to open the repository/,
            'the refusal names the guard';
        unlike $out, qr/Created task/, 'no card was created';
        is board_refs(), $before, "the checkout's refs/karr* are byte-identical";
    };
}

subtest 'a bare bin/karr child aimed at a scratch repository elsewhere still works' => sub {
    my $out = run_helper( 'open3', $else );
    like $out, qr/^Created task \d+: probe$/m, 'the card is created there' or diag $out;
    is board_refs(), $before, "the checkout's refs/karr* are untouched";
};

# The guard must not outrank what a test hands its child on the command line.
# It used to travel as -I<lib> in PERL5OPT, which perl puts ahead of the
# command line's -I: under `prove -b` the child then found blib/lib's shipped
# share dir and modules before the test's own. From a checkout only the order
# of @INC shows that, so it is what this checks.
subtest 'the guard leaves a child\'s own -I first in @INC' => sub {
    my $own = tempdir( CLEANUP => 1 );
    my $err = gensym;
    my $pid = open3( undef, my $o, $err, $^X, "-I$own", '-e',
        'print $INC[0], chr(10), ( $INC{q(TestSandbox.pm)} ? q(guarded) : q(bare) ), chr(10)' );
    my @got = <$o>;
    my $diag = do { local $/; <$err> } // '';
    waitpid $pid, 0;
    s/\r\n/\n/g for @got;    # CRLF from a child on MSWin32
    chomp @got;
    is $got[0], $own, 'the -I directory of the command line comes first' or diag $diag;
    is $got[1], 'guarded', 'and the guard is loaded all the same';
};

done_testing;
