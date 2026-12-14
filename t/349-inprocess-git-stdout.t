#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestKarr qw( run_karr );
use TestShell ();
use File::Temp qw( tempdir tempfile );
use Path::Tiny qw( path );

# k349: a git CLI child writes push --porcelain results to descriptor 1. The
# in-process runner must give that descriptor to its capture, not leave it
# pointed at TAP. A pre-receive hook makes git emit a rejected porcelain line;
# karr then exposes that parsed result in its user-facing failure.

plan skip_all => 'KARR_TEST_SUBPROC is set: this test is about the in-process runner'
    if $ENV{KARR_TEST_SUBPROC};
plan skip_all => 'needs a POSIX shell for the pre-receive hook'
    unless TestShell::have_sh();

my $work = tempdir( CLEANUP => 1 );
system( 'git', 'init', '-q', '--bare', "$work/origin.git" ) == 0
    or BAIL_OUT('git init --bare failed');
system( 'git', 'clone', '-q', "$work/origin.git", "$work/a" ) == 0
    or BAIL_OUT('git clone failed');
system( 'git', '-C', "$work/a", 'config', 'user.email', 'a@karr.test' ) == 0
    or BAIL_OUT('git config user.email failed');
system( 'git', '-C', "$work/a", 'config', 'user.name', 'agent-a' ) == 0
    or BAIL_OUT('git config user.name failed');
is run_karr( "$work/a", 'init' )->{exit}, 0, 'board initialised';

my $hook = path("$work/origin.git/hooks/pre-receive");
$hook->spew("#!/bin/sh\nexit 1\n");
chmod 0755, $hook->stringify or BAIL_OUT('chmod pre-receive hook failed');

# Watch descriptor 1 while karr runs. TestKarr captures its own stdout on a
# local glob, so an unfixed CLI child writes its porcelain into this file.
open my $saved, '>&', \*STDOUT or die "dup STDOUT: $!";
my ( $leak_fh, $leak_name ) = tempfile( DIR => $work );
open STDOUT, '>&', $leak_fh or die "redirect STDOUT: $!";

my $r = run_karr( "$work/a", 'create', 'probe', '--body', 'x' );

open STDOUT, '>&', $saved or die "restore STDOUT: $!";
my $leaked = path($leak_name)->slurp_raw;

isnt $r->{exit}, 0, 'the hook rejects the push';
like $r->{stderr}, qr/^Push rejected by the remote\./m,
    'the porcelain rejection reaches karr';
like $r->{stderr}, qr/pre-receive hook declined/,
    'the captured porcelain retains git\'s reason';
is $leaked, '', 'no git porcelain leaked onto descriptor 1'
    or diag $leaked;

done_testing;
