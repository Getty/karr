#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;

# k471: a test run that inherits GIT_DIR and friends (a git hook, `git rebase
# --exec`) must not write into that repository: `git -C DIR` does not override
# them. The test helpers clear them at load time.
#
# The repository the variables name here is a decoy in a tempdir. This file
# clears them for itself first, without relying on the helpers it tests, so it
# cannot write anywhere else even when they fail to.
my @GIT_VARS;
BEGIN {
    @GIT_VARS = qw(
        GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
        GIT_OBJECT_DIRECTORY
    );
    delete @ENV{@GIT_VARS};
}

use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();

use Cwd qw( abs_path );
use Path::Tiny qw( path );

my $ROOT = abs_path('.');

sub git_ok {
    my ( $dir, @args ) = @_;
    system( 'git', '-C', "$dir", @args ) == 0
        or BAIL_OUT("git @args failed in $dir");
    return;
}

sub build_decoy {
    my $decoy = Path::Tiny->tempdir;
    git_ok( $decoy, 'init', '-q' );
    git_ok( $decoy, 'config', 'user.email', 'decoy@karr.test' );
    git_ok( $decoy, 'config', 'user.name',  'decoy' );
    $decoy->child('kept')->spew("kept\n");
    git_ok( $decoy, 'add', 'kept' );
    git_ok( $decoy, '-c', 'commit.gpgsign=false', 'commit', '-q', '-m', 'decoy' );
    git_ok( $decoy, 'update-ref', 'refs/karr/decoy', 'HEAD' );
    return $decoy;
}

# Every file of the decoy, work tree and git directory alike, by content.
sub snapshot {
    my ($decoy) = @_;
    my %seen;
    $decoy->visit(
        sub {
            my ($p) = @_;
            $seen{ $p->relative($decoy) } = $p->is_dir ? 'dir' : $p->slurp_raw;
        },
        { recurse => 1 },
    );
    return \%seen;
}

sub unchanged_ok {
    my ( $before, $decoy, $name ) = @_;
    my $after = snapshot($decoy);
    my %path = ( %$before, %$after );
    my @changed = grep {
        ( $before->{$_} // '(absent)' ) ne ( $after->{$_} // '(absent)' )
    } sort keys %path;
    is_deeply( \@changed, [], "$name: the decoy is byte-for-byte unchanged" );
    return;
}

# What a test file does: load a helper, set up a repository of its own, set an
# identity, commit, and run karr there. It carries on after a failed step, so
# that every write it would make is made.
my %KARR = (
    TestEnv => 'system( $^X, "$ROOT/bin/karr", @args )',
    TestGit => 'system( $^X, "$ROOT/bin/karr", @args )',
    TestKarr => 'print STDERR TestKarr::run_karr( $dir, @args )->{stderr}',
);

sub child_script {
    my ($helper) = @_;
    my $load = "use $helper" . ( $helper eq 'TestKarr' ? ' ();' : ';' );
    return sprintf <<'PERL', $load, $KARR{$helper};
use strict;
use warnings;
%s
my ( $ROOT, $dir, @names ) = @ARGV;
print "inherited: $_\n" for grep { exists $ENV{$_} } @names;
system( 'git', 'init', '-q', $dir );
system( 'git', '-C', $dir, 'config', 'user.email', 'child@karr.test' );
system( 'git', '-C', $dir, 'config', 'user.name',  'child' );
open my $fh, '>', "$dir/file" or die "write $dir/file: $!";
print {$fh} "child\n";
close $fh;
system( 'git', '-C', $dir, 'add', 'file' );
system( 'git', '-C', $dir, '-c', 'commit.gpgsign=false', 'commit', '-q', '-m', 'child' );
for my $argv ( [ 'init', '--name', 'Child' ], [ 'create', 'Child card' ] ) {
    my @args = ( '--dir', $dir, @$argv );
    %s;
}
PERL
}

# Runs the child with %$inherited in its environment and checks both sides.
sub scene {
    my ( $name, $helper, $inherited ) = @_;
    my $decoy  = build_decoy();
    my $before = snapshot($decoy);
    my $work   = Path::Tiny->tempdir;
    my $script = $work->child('child.pl');
    $script->spew( child_script($helper) );
    my $scratch = $work->child('scratch');
    my $log     = $work->child('out');

    {
        local %ENV = %ENV;
        $ENV{$_} = $decoy->child( @{ $inherited->{$_} } )->stringify
            for keys %$inherited;
        open my $saved, '>&', \*STDOUT or die "save STDOUT: $!";
        open STDOUT, '>', "$log" or die "capture STDOUT: $!";
        my $rc = system( $^X, "-I$ROOT/lib", "-I$ROOT/t/lib", "$script",
            $ROOT, "$scratch", @GIT_VARS );
        open STDOUT, '>&', $saved or die "restore STDOUT: $!";
        is( $rc, 0, "$name: the child ran" );
    }

    is_deeply(
        [ grep { /^inherited: / } $log->lines( { chomp => 1 } ) ],
        [], "$name: none of the variables is left after loading $helper"
    );
    unchanged_ok( $before, $decoy, $name );

    # The child's writes, read with the variables cleared.
    ok( $scratch->child( '.git', 'config' )->exists,
        "$name: the scratch repository was created" )
        or return;
    my $read = sub {
        open my $fh, '-|', 'git', '-C', "$scratch", @_ or die "git: $!";
        my $out = do { local $/; <$fh> } // '';
        close $fh;
        chomp $out;
        return $out;
    };
    is( $read->(qw( config --local user.email )), 'child@karr.test',
        "$name: the identity went to the scratch repository" );
    is( $read->(qw( log -1 --format=%s HEAD )), 'child',
        "$name: so did the commit" );
    like( $read->(qw( for-each-ref --format=%(refname) refs/karr/tasks )),
        qr{\Arefs/karr/tasks/1/data\z}, "$name: and the karr card" )
        if $^O ne 'MSWin32';
    return;
}

for my $helper (qw( TestEnv TestGit TestKarr )) {
    subtest "GIT_DIR, loading $helper" => sub {
        scene( 'GIT_DIR', $helper, { GIT_DIR => ['.git'] } );
    };
}

# One at a time: GIT_WORK_TREE alone makes `git init` fail, which would keep
# the other three from ever writing.
my %OTHER = (
    GIT_WORK_TREE        => [],
    GIT_INDEX_FILE       => [ '.git', 'index' ],
    GIT_COMMON_DIR       => ['.git'],
    GIT_OBJECT_DIRECTORY => [ '.git', 'objects' ],
);
for my $var ( sort keys %OTHER ) {
    subtest "$var, without GIT_DIR" => sub {
        scene( $var, 'TestGit', { $var => $OTHER{$var} } );
    };
}

done_testing;
