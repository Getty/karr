#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
use TestSandbox;
use TestEnv;
use TestGit qw( require_git_c );
use Path::Tiny qw( path tempdir );
use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;
use App::karr::Task;

require_git_c();
sub sys { system(@_) == 0 or die "system @_: $?" }

my $work = tempdir( CLEANUP => 1 );
local $ENV{HOME} = "$work";
my $origin = "$work/origin.git";
my $repo = "$work/board";
my $hub = "$work/hub";
sys( 'git', 'init', '-q', '--bare', $origin );
sys( 'git', 'clone', '-q', $origin, $repo );
sys( 'git', 'init', '-q', $hub );
my $git = App::karr::Git->new( dir => $repo );
$git->write_config_ref( { board => { name => 'Board' } } );
$git->save_task_ref( App::karr::Task->new( id => 1, title => 'Ready', status => 'todo' ) );
ok $git->push, 'publish board';
my $healthy = "$work/healthy";
my $healthy_origin = "$work/healthy.git";
sys( 'git', 'init', '-q', '--bare', $healthy_origin );
sys( 'git', 'clone', '-q', $healthy_origin, $healthy );
my $healthy_git = App::karr::Git->new( dir => $healthy );
$healthy_git->write_config_ref( { board => { name => 'Healthy' } } );
$healthy_git->save_task_ref( App::karr::Task->new( id => 1, title => 'Healthy', status => 'todo' ) );
ok $healthy_git->push, 'publish independent healthy board';
my $chain = App::karr::Foundation::ChainStore->new( git => App::karr::Git->new( dir => $hub ) );
my $marker = "$work/shell-ran";
my $healthy_marker = "$work/healthy-ran";
$chain->write_chain( [
  { id => 1, kind => 'shell', repo => $repo, ticket => 1,
    precheck => 'ticket_status == todo', command => "touch $marker" },
  { id => 2, kind => 'shell', repo => $healthy, ticket => 1,
    precheck => 'ticket_status == todo', command => "touch $healthy_marker" },
] );
my $cfg = path("$work/config.yml");
$cfg->spew_utf8( "hub: $hub\ndirs:\n  - $repo\n  - $healthy\n" );
sys( 'git', '-C', $repo, 'remote', 'set-url', 'origin', "$work/missing.git" );
my $pull = eval { App::karr::Git->new( dir => $repo )->pull };
is $@, '', 'transport failure is not an exception';
ok !$pull, 'transport failure really returns false';
my @warnings;
{
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  App::karr::Foundation->new( config => "$cfg" )->run('chain');
}
ok !path($marker)->exists, 'no shell step runs on a stale board';
ok path($healthy_marker)->exists, 'independent healthy board runs in the same tick';
my ( $step ) = grep { $_->{id} eq '1' } $chain->steps;
is $step->{state}, 'pending', 'the skipped step remains pending';
ok scalar( grep { index( $_, $repo ) >= 0 } @warnings ), 'failure names the board';
path($marker)->remove if path($marker)->exists;
sys( 'git', '-C', $repo, 'remote', 'set-url', 'origin', $origin );
App::karr::Foundation->new( config => "$cfg" )->run('chain');
ok path($marker)->exists, 'the pending step runs after recovery';
( $step ) = grep { $_->{id} eq '1' } $chain->steps;
is $step->{state}, 'done', 'recovered step completes';
subtest 'chain step remains pending on a real pull refusal' => sub {
  my $dir = tempdir( CLEANUP => 1 );
  my $remote = "$dir/origin.git";
  my $publisher = "$dir/publisher";
  my $stale = "$dir/stale";
  my $local_hub = "$dir/hub";
  sys( 'git', 'init', '-q', '--bare', $remote );
  sys( 'git', 'clone', '-q', $remote, $publisher );
  sys( 'git', 'clone', '-q', $remote, $stale );
  sys( 'git', 'init', '-q', $local_hub );
  my $publisher_git = App::karr::Git->new( dir => $publisher );
  $publisher_git->write_config_ref( { board => { name => 'Refusal' } } );
  $publisher_git->save_task_ref( App::karr::Task->new(
    id => 1, title => 'Before', status => 'todo' ) );
  ok $publisher_git->push, 'publish initial board';
  ok( App::karr::Git->new( dir => $stale )->pull, 'stale clone receives board' );
  my $task = $publisher_git->load_task_ref(1);
  $task->title('Remote edit');
  $publisher_git->save_task_ref($task);
  ok $publisher_git->push, 'publish the remote edit';
  my $lock = path("$stale/.git/refs/karr/tasks/1/data.lock");
  $lock->parent->mkpath;
  $lock->touch;
  my $result = eval { App::karr::Git->new( dir => $stale )->pull };
  ok !$result, 'the pull refuses the locked ref';
  like $@, qr/could not apply the remote's version/, 'refusal really throws';

  my $local_chain = App::karr::Foundation::ChainStore->new(
    git => App::karr::Git->new( dir => $local_hub ) );
  my $sentinel = "$dir/shell-ran";
  $local_chain->write_chain( [ { id => 1, kind => 'shell', repo => $stale,
    ticket => 1, precheck => 'ticket_status == todo', command => "touch $sentinel" } ] );
  my $config = path("$dir/config.yml");
  $config->spew_utf8( "hub: $local_hub\ndirs:\n  - $stale\n" );
  my @refusals;
  {
    local $SIG{__WARN__} = sub { push @refusals, @_ };
    App::karr::Foundation->new( config => "$config" )->run('chain');
  }
  ok !path($sentinel)->exists, 'refusal starts no shell';
  my ( $pending ) = $local_chain->steps;
  is $pending->{state}, 'pending', 'refused step remains pending';
  ok scalar( grep { index( $_, $stale ) >= 0 } @refusals ), 'refusal names the board';
  $lock->remove;
  App::karr::Foundation->new( config => "$config" )->run('chain');
  ok path($sentinel)->exists, 'step runs when the refusal is resolved';
  ( $pending ) = $local_chain->steps;
  is $pending->{state}, 'done', 'recovered step completes';
};

done_testing;
