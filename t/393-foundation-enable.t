#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
use TestSandbox;
use TestEnv;
use TestGit qw( require_git_c );
use TestKarr qw( run_karr );
use Path::Tiny qw( path tempdir );
use App::karr::Foundation;
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;

require_git_c();

sub sys { system(@_) == 0 or die "system @_: $?" }
sub store_of {
  my ( $repo ) = @_;
  return App::karr::BoardStore->new( git => App::karr::Git->new( dir => $repo ) );
}
sub karr {
  my ( $repo, @args ) = @_;
  my $r = run_karr( $repo, '--dir', $repo, @args );
  die "karr @args: $r->{stderr}" if $r->{exit};
  return $r;
}

for my $concurrent ( 1, 2 ) {
  for my $mixed ( 0, 1 ) {
    subtest "parked board refresh, concurrent=$concurrent mixed=$mixed" => sub {
      my $work = tempdir( CLEANUP => 1 );
      local $ENV{HOME} = "$work";
      my $remote = "$work/origin.git";
      my $a = "$work/a";
      my $b = "$work/b";
      sys( 'git', 'init', '-q', '--bare', $remote );
      for my $repo ( $a, $b ) {
        sys( 'git', 'clone', '-q', $remote, $repo );
        sys( 'git', '-C', $repo, 'config', 'user.name', 'test' );
        sys( 'git', '-C', $repo, 'config', 'user.email', 'agent@example.invalid' );
      }
      karr( $a, 'init' );
      my $git = App::karr::Git->new( dir => $a );
      $git->save_task_ref( App::karr::Task->new( id => 1, title => 'Ready', status => 'todo' ) );
      ok $git->push, 'publish test board';
      ok( App::karr::Git->new( dir => $b )->pull, 'clone receives board' );
      karr( $a, 'disable', '--reason', 'paused' );
      ok( App::karr::Git->new( dir => $b )->pull, 'clone receives disable' );
      path("$b/.karr")->spew_utf8(
        "command: touch $b/agent-ran\non_idle: always-run\n"
        . "on_drained: touch $b/hook-ran\nmax_runtime: 5\n" );
      my $dirs = "  - $b\n";
      if ( $mixed ) {
        my $healthy = "$work/healthy";
        sys( 'git', 'init', '-q', $healthy );
        my $g = App::karr::Git->new( dir => $healthy );
        $g->write_config_ref( { board => { name => 'Healthy' } } );
        $g->save_task_ref( App::karr::Task->new( id => 1, title => 'Healthy', status => 'todo' ) );
        path("$healthy/.karr")->spew_utf8(
          "command: touch $healthy/agent-ran\non_idle: always-run\nmax_runtime: 5\n" );
        $dirs .= "  - $healthy\n";
      }
      my $cfg = path("$work/config.yml");
      $cfg->spew_utf8( "concurrent: $concurrent\ndirs:\n$dirs" );
      my $run = sub {
        my ( %options ) = @_;
        return App::karr::Foundation->new( config => "$cfg", %options )->run;
      };
      $run->( force => 1 );
      ok !path("$b/agent-ran")->exists, 'disabled board stays inert even under force';
      ok !path("$b/hook-ran")->exists, 'disabled board runs no hook';
      ok( !App::karr::Git->new( dir => $b )->load_task_ref(1)->has_blocked,
        'disabled board does not auto-block its task' );
      ok path("$work/healthy/agent-ran")->exists, 'healthy board runs independently' if $mixed;
      is( store_of($b)->foundation_reason, 'paused', 'disabled reason remains visible' );
      karr( $a, 'enable' );
      $run->( dry_run => 1 );
      ok( !store_of($b)->foundation_enabled, 'dry run does not refresh board state' );
      $run->( status => 1 );
      ok !path("$b/agent-ran")->exists, 'dry run and status start no agent';
      ok( !store_of($b)->foundation_enabled, 'status does not refresh board state' );
      sys( 'git', '-C', $b, 'remote', 'set-url', 'origin', "$work/missing.git" );
      $run->( force => 1 );
      ok !path("$b/agent-ran")->exists, 'failed refresh keeps parked board inert';
      ok !path("$b/hook-ran")->exists, 'failed refresh starts no hook';
      ok( !store_of($b)->foundation_enabled, 'failed refresh leaves the board disabled' );
      sys( 'git', '-C', $b, 'remote', 'set-url', 'origin', $remote );
      $run->();
      ok( store_of($b)->foundation_enabled, 'normal tick refreshes the enabled flag' );
      ok path("$b/agent-ran")->exists, 'normal tick learns the remote enable and runs';
      path("$b/agent-ran")->remove if path("$b/agent-ran")->exists;
      karr( $a, 'disable', '--reason', 'paused again' );
      $run->();
      ok !path("$b/agent-ran")->exists, 'remote disable prevents a new start after pull';
      ok( !store_of($b)->foundation_enabled, 'remote disable refreshes the disabled flag' );
      is( store_of($b)->foundation_reason, 'paused again', 'new disable reason is refreshed' );
    };
  }
}

subtest 'unconfigured fleet remains read-only and does not refresh' => sub {
  my $work = tempdir( CLEANUP => 1 );
  local $ENV{HOME} = "$work";
  my $remote = "$work/origin.git";
  my $a = "$work/a";
  my $b = "$work/b";
  sys( 'git', 'init', '-q', '--bare', $remote );
  for my $repo ( $a, $b ) {
    sys( 'git', 'clone', '-q', $remote, $repo );
    sys( 'git', '-C', $repo, 'config', 'user.name', 'test' );
    sys( 'git', '-C', $repo, 'config', 'user.email', 'agent@example.invalid' );
  }
  karr( $a, 'init' );
  karr( $a, 'disable', '--reason', 'parked' );
  ok( App::karr::Git->new( dir => $b )->pull, 'clone receives disabled board' );
  ok( !store_of($b)->foundation_enabled, 'clone is disabled before remote enable' );
  karr( $a, 'enable' );
  my $config = path("$work/config.yml");
  $config->spew_utf8( "dirs:\n  - $b\n" );
  is( App::karr::Foundation->new( config => "$config" )->run, 0,
    'unconfigured fleet can show its overview' );
  ok( !store_of($b)->foundation_enabled, 'overview does not pull the remote enable' );
  is( store_of($b)->foundation_reason, 'parked', 'the local reason remains unchanged' );
  ok !path("$b/.karr.state")->exists, 'overview writes no execution state';
  ok !path("$b/.karr.log")->exists, 'overview starts no agent or hook';
};

done_testing;
