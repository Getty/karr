#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c short_deadline );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();

use Path::Tiny qw( path );
use TestDenied qw( new_scene run );
use App::karr::Git;

# Ticket k506: the refusals about a ref lock file told the user to look under
# .git/refs/. A linked worktree has a file for .git and its refs in the clone's
# git directory, a bare repository has no .git, and from a subdirectory the
# relative path does not resolve. Each message names the refs directory as it
# can be opened from where karr ran.

sub git_ok {
    my ( $dir, @args ) = @_;
    is system( 'git', '-C', $dir, @args ), 0, "git $args[0]";
}

# Each layout returns where karr is run and the git directory holding the refs.
my %LAYOUT = (
    'an ordinary clone' => sub {
        my ($s) = @_;
        return ( $s->{clone}, "$s->{clone}/.git" );
    },
    'a subdirectory of the clone' => sub {
        my ($s) = @_;
        path("$s->{clone}/sub")->mkpath;
        return ( "$s->{clone}/sub", "$s->{clone}/.git" );
    },
    'a linked worktree' => sub {
        my ($s) = @_;
        git_ok( $s->{clone}, qw( -c user.name=a -c user.email=a@karr.test
            commit -q --allow-empty -m base ) );
        git_ok( $s->{clone}, qw( worktree add -q --detach ), "$s->{work}/wt" );
        return ( "$s->{work}/wt", "$s->{clone}/.git" );
    },
    'a bare repository' => sub {
        my ($s) = @_;
        return clone_as( $s, 'bare', '--bare' );
    },
    'a clone with a separate git directory' => sub {
        my ($s) = @_;
        return clone_as( $s, 'split', "--separate-git-dir=$s->{work}/split.git" );
    },
);

sub clone_as {
    my ( $s, $name, $option ) = @_;
    my $dir = "$s->{work}/$name";
    is system("git clone -q '$option' '$s->{origin}' '$dir' 2>/dev/null"), 0, "git clone $name";
    git_ok( $dir, qw( config user.email c@karr.test ) );
    git_ok( $dir, qw( config user.name agent-c ) );
    is run( { clone => $dir }, 'sync' )->{exit}, 0, 'it has the board';
    return ( $dir, $name eq 'bare' ? $dir : "$s->{work}/$name.git" );
}

# Where the text is short: run from the root of the repository that holds it.
my %NAMED = (
    'an ordinary clone' => '.git/refs/',
    'a bare repository' => 'refs/',
);

# The message each scene produces. Each one leaves $lock in the way, runs karr
# and returns its result.
my %SCENE = (
    'the mirror of the board identity' => sub {
        my ( $s, $dir, $gitdir ) = @_;
        my $lock = lock_ref( $gitdir, 'refs/karr-remote/origin/meta/board-id' );
        git_ok( $s->{origin}, qw( update-ref -d refs/karr/meta/board-id ) );
        my $r = run( { clone => $dir }, qw( sync --pull ) );
        like $r->{stderr}, qr/could not update the mirror of 'origin'/, 'that message';
        return ( $r, $lock );
    },
    "a ref the remote's version cannot be written to" => sub {
        my ( $s, $dir, $gitdir ) = @_;
        my $lock = lock_ref( $gitdir, 'refs/karr/tasks/1/data' );
        git_ok( $s->{origin}, qw( update-ref refs/karr/tasks/1/data refs/karr/tasks/2/data ) );
        my $r = run( { clone => $dir }, qw( sync --pull ) );
        like $r->{stderr}, qr{of refs/karr/tasks/1/data\.\nAnother karr process}, 'that message';
        return ( $r, $lock );
    },
    'a locked ref beside a clashing name' => sub {
        my ( $s, $dir, $gitdir ) = @_;
        # A ref on the origin that card 3, which exists only here, lies below.
        git_ok( $s->{origin}, qw( update-ref refs/karr/tasks/3 refs/karr/tasks/2/data ) );
        is run( { clone => $dir }, qw( create Three --local-only ) )->{exit}, 0,
            'card 3 exists only here';
        my $lock = lock_ref( $gitdir, 'refs/karr/tasks/1/data' );
        git_ok( $s->{origin}, qw( update-ref refs/karr/tasks/1/data refs/karr/tasks/2/data ) );
        my $r = run( { clone => $dir }, qw( sync --pull ) );
        like $r->{stderr}, qr/Git cannot store both.*\nAnother karr process is writing refs\/karr\/tasks\/1\/data/,
            'that message';
        return ( $r, $lock );
    },
);

sub lock_ref {
    my ( $gitdir, $ref ) = @_;
    my $lock = path("$gitdir/$ref.lock");
    $lock->parent->mkpath;
    $lock->spew_raw(q{});
    return $lock;
}

for my $layout ( sort keys %LAYOUT ) {
    for my $message ( sort keys %SCENE ) {
        subtest "$layout: $message" => sub {
            local $App::karr::Git::CAS_DEADLINE = short_deadline();
            my $s = new_scene( seed => 2 );
            my ( $dir, $gitdir ) = $LAYOUT{$layout}->($s);
            my ( $r, $lock ) = $SCENE{$message}->( $s, $dir, $gitdir );
            is $r->{exit}, 1, 'refused';

            my ($name) = $r->{stderr} =~ /\.lock file under (.+?) was left behind/;
            ok defined $name, 'a directory is named' or return diag $r->{stderr};
            my $named = path($name)->absolute($dir);
            ok -d "$named", "and $name exists from where karr ran"
                or return diag $r->{stderr};
            like $name, qr{/\z}, 'written as a directory';
            ok $named->realpath->subsumes( $lock->realpath ), 'with the lock file below it';
            is $name, $NAMED{$layout}, 'relative to where karr ran' if $NAMED{$layout};
            diag $r->{stderr} if $ENV{KARR_TEST_DIAG};

            $lock->remove;
            my $again = run( { clone => $dir }, qw( sync --pull ) );
            unlike $again->{stderr}, qr/\.lock file/, 'removing it ends the lock complaint';
        };
    }
}

done_testing;
