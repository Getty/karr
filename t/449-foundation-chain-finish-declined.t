#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();

use Path::Tiny qw( path tempdir );

use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;

# Ticket k449: a chain step whose result the compare-and-swap declines is
# reported as not recorded, not with the line of a step written back.
#
# Throwaway hub and repository, and a shell step that only writes a marker.

my @KEEP;

sub make_repo {
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  system( 'git', '-C', "$dir", 'init', '-q' ) == 0 or die 'git init';
  system( 'git', '-C', "$dir", 'config', 'user.email', 'fleet@example.com' ) == 0 or die;
  system( 'git', '-C', "$dir", 'config', 'user.name', 'Fleet' ) == 0 or die;
  return $dir;
}

sub chain_store {
  my ( $hub ) = @_;
  return App::karr::Foundation::ChainStore->new(
    git => App::karr::Git->new( dir => "$hub" ) );
}

sub tick {
  my ( $hub ) = @_;
  my $file = Path::Tiny->tempfile;
  open my $save, '>&', \*STDOUT or die "dup stdout: $!";
  open STDOUT, '>', "$file"     or die "redirect stdout: $!";
  binmode STDOUT, ':encoding(UTF-8)';
  my $exit = eval {
    App::karr::Foundation->new( _config_data => { hub => "$hub" } )->run('chain');
  };
  my $error = $@;
  open STDOUT, '>&', $save or die "restore stdout: $!";
  close $save;
  die $error if $error;
  return $file->slurp_utf8;
}

# One tick over one shell step, with another writer getting in between the
# read and the write of the step's result: it puts the step back to pending.
sub raced_tick {
  my ( $command ) = @_;
  my $repo = make_repo();
  my $hub  = make_repo();
  chain_store($hub)->write_chain(
    [ { id => 1, kind => 'shell', repo => "$repo", command => $command } ] );

  my $ref   = chain_store($hub)->STEP_ROOT . '1';
  my $raced = 0;
  my $out;
  {
    no warnings 'redefine';
    my $write = \&App::karr::Git::write_ref_cas;
    local *App::karr::Git::write_ref_cas = sub {
      my ( $git, $name, $content, $old ) = @_;
      if ( $name eq $ref && $content =~ /^finished:/m && !$raced++ ) {
        my ( undef, $claimed ) = $git->read_ref_with_oid($ref);
        $claimed =~ s/^state: running$/state: pending/m or die 'no running step';
        $git->write_ref( $ref, $claimed );
      }
      return $write->(@_);
    };
    $out = tick($hub);
  }
  is $raced, 1, 'the other writer got in';
  return ( $out, chain_store($hub)->step(1), $repo, $hub );
}

for my $case ( [ 'done', 'echo ran >> marker', 'exit=0' ],
               [ 'failed', 'echo ran >> marker; exit 3', 'exit=3' ] )
{
  my ( $state, $command, $detail ) = @$case;
  subtest "a $state step whose result is declined" => sub {
    my ( $out, $step, $repo, $hub ) = raced_tick($command);

    is $step->{state}, 'pending', 'the step is as the other writer left it';
    my @lines = grep { /\Astep 1 / } split /\n/, $out;
    is scalar @lines, 1, 'one line about the step' or diag $out;
    like $lines[0] // '',
      qr/\Astep 1 \(shell\) in \Q$repo\E: result not recorded, the step changed under this run \($state -- \Q$detail\E\); the next tick goes by the step as it now stands\z/,
      'which says the result was not recorded';

    tick($hub);
    note 'runs after a second tick: '
      . scalar( () = path($repo)->child('marker')->slurp_utf8 =~ /^ran$/mg );
  };
}

subtest 'control: a recorded result has the ordinary line' => sub {
  my $repo = make_repo();
  my $hub  = make_repo();
  chain_store($hub)->write_chain(
    [ { id => 1, kind => 'shell', repo => "$repo", command => 'true' } ] );
  like tick($hub), qr/^step 1 \(shell\) in \Q$repo\E: done -- exit=0$/m, 'done';
};

done_testing;
