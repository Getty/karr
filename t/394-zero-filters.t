#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestKarr qw( run_karr );
use File::Temp qw( tempdir );
use App::karr::Encoding qw( from_octets json_decode );
use App::karr::Git;
use App::karr::BoardStore;

sub cmd {
  my ( $repo, @args ) = @_;
  return run_karr( $repo, '--dir', $repo, @args );
}

sub board {
  my $repo = tempdir( CLEANUP => 1 );
  system( 'git', 'init', '-q', $repo ) == 0 or BAIL_OUT('git init');
  system( 'git', '-C', $repo, 'config', 'user.email', 'test@example.com' ) == 0 or BAIL_OUT('git email');
  system( 'git', '-C', $repo, 'config', 'user.name', 'Test User' ) == 0 or BAIL_OUT('git name');
  my $init = cmd( $repo, 'init', '--name', 'Zero filters' );
  is( $init->{exit}, 0, 'board initialized' ) or diag $init->{stderr};
  for my $args (
    [ 'First', '--status', 'todo' ],
    [ 'Second', '--status', 'todo', '--tags', '0,other', '--assignee', '0' ],
  ) {
    my $rv = cmd( $repo, 'create', @$args );
    is( $rv->{exit}, 0, 'fixture created' ) or diag $rv->{stderr};
  }
  return $repo;
}

sub json_cmd {
  my ( $repo, @args ) = @_;
  my $rv = cmd( $repo, @args, '--json' );
  is( $rv->{exit}, 0, "@args succeeds" ) or diag $rv->{stderr};
  my $data = eval { json_decode( from_octets( $rv->{stdout} ) ) };
  ok( defined $data, "@args emits JSON" ) or diag $rv->{stdout};
  return $data;
}

sub picked_log_ids {
  my ($repo) = @_;
  my $log = json_cmd( $repo, 'log', '--action', 'pick' );
  return [ map { 0 + $_->{task_id} } @{ ref $log eq 'ARRAY' ? $log : [] } ];
}

subtest 'list filters retain literal zero in JSON and text' => sub {
  my $repo = board();
  local $ENV{KARR_CLAIM};
  delete $ENV{KARR_CLAIM};
  my $all = json_cmd( $repo, 'list' );
  is_deeply( [ map { 0 + $_->{id} } @$all ], [1, 2], 'unfiltered order unchanged' );
  my $unlimited = json_cmd( $repo, 'list', '--limit', '0' );
  is_deeply( [ map { 0 + $_->{id} } @$unlimited ], [1, 2], 'numeric limit zero remains unlimited' );
  for my $args (
    [ '--tag', '0' ],
    [ '--assignee', '0' ],
    [ '--search', '0' ],
    [ '--tag', '0', '--assignee', '0', '--search', '0' ],
  ) {
    my $rows = json_cmd( $repo, 'list', @$args );
    is_deeply( [ map { 0 + $_->{id} } @{ ref $rows eq 'ARRAY' ? $rows : [] } ], [2], join( ' ', @$args ) . ' selects only Second' );
    my $text = cmd( $repo, 'list', @$args );
    is( $text->{exit}, 0, 'text ' . join( ' ', @$args ) . ' succeeds' ) or diag $text->{stderr};
    like( $text->{stdout}, qr/Second/, 'matching title shown' );
    unlike( $text->{stdout}, qr/First/, 'other title excluded' );
  }
  my $none = json_cmd( $repo, 'list', '--tag', '0', '--assignee', 'nobody' );
  is_deeply( $none, [], 'combined no-match filter returns empty list' );
};

for my $format ( 'json', 'text', 'comma' ) {
  subtest "pick zero tag ($format) claims only matching card" => sub {
    my $repo = board();
    my @filter = ( '--tags', $format eq 'comma' ? '0,absent' : '0' );
    if ( $format eq 'text' ) {
      my $rv = cmd( $repo, 'pick', @filter, '--claim', 'tester' );
      is( $rv->{exit}, 0, 'text pick succeeds' ) or diag $rv->{stderr};
      like( $rv->{stdout}, qr/Second/, 'text identifies matching card' );
      unlike( $rv->{stdout}, qr/First/, 'text excludes first card' );
    } else {
      my $picked = json_cmd( $repo, 'pick', @filter, '--claim', 'tester' );
      is( $picked->{id}, 2, 'JSON identifies matching card' );
    }
    my $first = json_cmd( $repo, 'show', 1 );
    my $second = json_cmd( $repo, 'show', 2 );
    ok( !defined $first->{claimed_by} || $first->{claimed_by} eq '', 'first stored card remains unclaimed' );
    is( $second->{claimed_by}, 'tester', 'second stored card has claim' );
    is_deeply( picked_log_ids($repo), [2], 'activity records only matching pick' );
  };
}

subtest 'no matching zero tag never claims or logs a pick' => sub {
  my $repo = board();
  my $edit = cmd( $repo, 'edit', 2, '--remove-tag', '0' );
  is( $edit->{exit}, 0, 'remove matching tag' ) or diag $edit->{stderr};
  my $picked = json_cmd( $repo, 'pick', '--tags', '0', '--claim', 'tester' );
  is_deeply( $picked, { picked => undef }, 'empty pick JSON' );
  for my $id (1, 2) {
    my $task = json_cmd( $repo, 'show', $id );
    ok( !defined $task->{claimed_by} || $task->{claimed_by} eq '', "task $id remains unclaimed" );
  }
  is_deeply( picked_log_ids($repo), [], 'no pick recorded in activity' );
};

subtest 'custom status and priority zero are real filters' => sub {
  my $repo = board();
  my $store = App::karr::BoardStore->new( git => App::karr::Git->new( dir => $repo ) );
  my $config = $store->effective_config;
  $config->{statuses} = [ 'backlog', 'todo', '0', 'done', 'archived' ];
  $config->{priorities} = [ '0', 'medium', 'high' ];
  $store->save_config($config);
  my $create = cmd( $repo, 'create', 'Zero custom', '--status', '0', '--priority', '0' );
  is( $create->{exit}, 0, 'custom card created' ) or diag $create->{stderr};
  my $done = cmd( $repo, 'create', 'Finished card', '--status', 'done' );
  is( $done->{exit}, 0, 'done card created' ) or diag $done->{stderr};
  my $default = cmd( $repo, 'list' );
  is( $default->{exit}, 0, 'default list succeeds' ) or diag $default->{stderr};
  like( $default->{stdout}, qr/1 done hidden/, 'default footer reports the hidden done card' );
  my $zero = cmd( $repo, 'list', '--status', '0' );
  is( $zero->{exit}, 0, 'status zero list succeeds' ) or diag $zero->{stderr};
  like( $zero->{stdout}, qr/^1 task\(s\)\s*$/m, 'status zero footer has the filtered count only' );
  unlike( $zero->{stdout}, qr/done hidden/, 'explicit status does not report default hidden-card hint' );
  for my $args ( [ '--status', '0' ], [ '--priority', '0' ], [ '--status', '0', '--priority', '0' ] ) {
    my $rows = json_cmd( $repo, 'list', @$args );
    is_deeply( [ map { 0 + $_->{id} } @{ ref $rows eq 'ARRAY' ? $rows : [] } ], [3], join( ' ', @$args ) . ' selects custom card' );
    my $text = cmd( $repo, 'list', @$args );
    is( $text->{exit}, 0, 'text ' . join( ' ', @$args ) . ' succeeds' );
    like( $text->{stdout}, qr/Zero custom/, 'custom card shown' );
    unlike( $text->{stdout}, qr/First|Second/, 'other cards excluded' );
  }
  my $picked = json_cmd( $repo, 'pick', '--status', '0', '--claim', 'tester' );
  is( $picked->{id}, 3, 'pick selects custom status zero' );
  my $moved = json_cmd( $repo, 'pick', '--status', 'todo', '--tags', '0', '--move', '0', '--claim', 'tester' );
  is( $moved->{id}, 2, 'pick --move 0 selects the tagged todo card' );
  my $stored = json_cmd( $repo, 'show', 2 );
  is( $stored->{status}, '0', 'pick --move 0 persists custom status zero' );
};

done_testing;
