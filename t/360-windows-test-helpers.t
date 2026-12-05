#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use lib 't/lib';
use TestShell ();

# k358: the helpers under t/lib found git with `split /:/, $PATH` and `-x
# "$_/git"` and wrote a #!/bin/sh stand-in, so on MSWin32 (`;` separator,
# git.exe) they died with "no git binary on PATH". The lookup and the stand-in
# now follow the platform, and the Windows forms are checked here from a
# machine that is not Windows by handing them the Windows PATH and OS name.

subtest 'find_exe on a Windows PATH' => sub {
    my $d1 = tempdir( CLEANUP => 1 );
    my $d2 = tempdir( CLEANUP => 1 );
    path("$d2/git.exe")->spew('MZ');    # no exec bit: Windows has none
    chmod 0644, "$d2/git.exe";
    my $path = join ';', 'C:\\no\\such\\dir', $d1, $d2;
    is( TestShell::find_exe( 'git', $path, 'MSWin32' ), "$d2/git.exe",
        'the `;`-separated PATH is split and git.exe found' );
    is( TestShell::find_exe( 'git', "$d1;C:\\no", 'MSWin32' ), undef,
        'none of the entries has it: undef' );
};

subtest 'find_exe on a POSIX PATH' => sub {
    plan skip_all => '-x is false for a file without .exe/.cmd/.bat on MSWin32: the POSIX lookup cannot be simulated there'
        if $^O eq 'MSWin32';
    my $d = tempdir( CLEANUP => 1 );
    path("$d/git")->spew('#!/bin/sh');
    chmod 0644, "$d/git";
    is( TestShell::find_exe( 'git', "/no/such:$d", 'linux' ), undef, 'not executable: not found' );
    chmod 0755, "$d/git";
    is( TestShell::find_exe( 'git', "/no/such:$d", 'linux' ), "$d/git", 'executable: found, `:` splits' );
};

subtest 'the stand-in git' => sub {
    require TestDenied;
    my $bin = path( tempdir( CLEANUP => 1 ) );
    my $f = TestDenied::write_git_shim( $bin, '/tmp/x/calls.log', '/usr/bin/git', 'MSWin32' );
    is( $f->basename, 'git.cmd', 'a git.cmd on Windows: what a PATH lookup of git finds' );
    my $text = $f->slurp_raw;
    like( $text, qr/\r\n/, 'with the line ends cmd.exe wants' );
    like( $text, qr/%\*/, 'passing its arguments on' );
    unlike( $text, qr{#!/bin/sh}, 'and no sh script' );
    $f = TestDenied::write_git_shim( $bin, '/tmp/x/calls.log', '/usr/bin/git', 'linux' );
    is( $f->basename, 'git', 'a script named git elsewhere' );
    like( $f->slurp, qr{\A#!/bin/sh}, 'for sh' );
};

subtest 'capture_stdout, in memory and through a file' => sub {
    require TestCapture;
    for my $how ( 'memory', 'file' ) {
        my $f = $how eq 'file';
        TestCapture::capture_stdout( sub { print "hello\n"; system( $^X, '-e', 'print qq(child\n)' ) }, \my $out, $f );
        like( $out, qr/\Ahello\n/, "$how: what the code printed is captured" );
        eval { TestCapture::capture_stdout( sub { print "x"; die "boom\n" }, \my $o2, $f ) };
        is( $@, "boom\n", "$how: a death is rethrown" );
    }
};

done_testing;
