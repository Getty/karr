#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use Config ();
use Cwd qw( abs_path );
use File::Copy qw( copy );
use File::Temp qw( tempdir );
use IPC::Open3 qw( open3 );
use Symbol qw( gensym );

# k382: TestSandbox hands the set of protected repositories to child processes
# in KARR_TEST_PROTECTED_GITDIRS. Run from an unpacked dist, outside any
# repository, that set is empty. Windows removes a variable that is set to the
# empty string, so a child could not tell "nothing to protect" from "not
# computed", computed the set from its own working directory and refused the
# scratch repository it was meant to work on.
#
# The helper below is such a test process: its copy of TestSandbox lives
# outside any repository and it starts outside one. Before starting bin/karr it
# drops every empty variable, which is what Windows does to a child's
# environment.

my $root = abs_path('.');
my $work = abs_path( tempdir( CLEANUP => 1 ) );
my $tlib = "$work/tlib";
my $repo = "$work/repo";

mkdir $tlib or die "mkdir $tlib: $!";
for my $module (qw( TestSandbox.pm TestClosures.pm )) {    # one loads the other
    copy( "$root/t/lib/$module", "$tlib/$module" ) or die "copy: $!";
}

sub git_ok { return system( 'git', @_ ) == 0 }
git_ok( 'init', '-q', $repo ) or BAIL_OUT("git init $repo failed");
git_ok( '-C', $repo, 'config', 'user.email', 'dev@karr.test' ) or BAIL_OUT('git config failed');
git_ok( '-C', $repo, 'config', 'user.name', 'dev' ) or BAIL_OUT('git config failed');

my $helper = "$work/helper.pl";
open my $fh, '>', $helper or die "open $helper: $!";
print {$fh} <<'PERL';
use strict; use warnings;
use TestSandbox;
my ( $bin, $repo ) = @ARGV;
print 'protected=', scalar( TestSandbox::protected() ), "\n";
delete @ENV{ grep { !length $ENV{$_} } keys %ENV };
chdir $repo or die "chdir $repo: $!";
open STDERR, '>&', \*STDOUT or die "dup: $!";
system( $^X, $bin, 'init' ) == 0 or print "karr init failed\n";
PERL
close $fh or die "close $helper: $!";

my $out = do {
    # Nothing of this process's own guard is inherited: not its protected set,
    # not the -MTestSandbox it put in PERL5OPT, not its t/lib in PERL5LIB.
    local $ENV{PERL5LIB} = join $Config::Config{path_sep},
        grep { length && !-e "$_/TestSandbox.pm" }
        split /\Q$Config::Config{path_sep}\E/, $ENV{PERL5LIB} // '';
    local $ENV{PERL5OPT} = $ENV{PERL5OPT} // '';
    $ENV{PERL5OPT} =~ s/(?:\A|\s)-MTestSandbox(?=\s|\z)//g;
    delete local $ENV{KARR_TEST_PROTECTED_GITDIRS};
    chdir $work or die "chdir $work: $!";
    my $err = gensym;
    my $pid = open3( undef, my $o, $err, $^X, "-I$root/lib", "-I$tlib",
        $helper, "$root/bin/karr", $repo );
    my $got = do { local $/; <$o> } // '';
    $got .= do { local $/; <$err> } // '';
    waitpid $pid, 0;
    chdir $root or die "chdir $root: $!";
    $got =~ s/\r\n/\n/g;    # CRLF from a child on MSWin32
    $got;
};

plan skip_all => 'the temporary directory is inside a git repository'
    if $out =~ /^protected=[1-9]/m;

like $out, qr/^protected=0$/m, 'outside any repository nothing is protected'
    or diag $out;
unlike $out, qr/TestSandbox \(k369\)/,
    'the child does not protect its own working directory';
unlike $out, qr/karr init failed/, 'and karr init works there' or diag $out;
ok scalar `git -C "$repo" for-each-ref refs/karr/config`,
    'the board is in the scratch repository';

done_testing;
