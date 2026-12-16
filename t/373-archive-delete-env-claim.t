#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestKarr qw( run_karr );
use File::Temp qw( tempdir );
use App::karr::Git;
use App::karr::ActivityLog;

# Ticket k373. archive and delete took --claim (#269) but did not compose
# App::karr::Role::ClaimDefault, so they were the two claim-checking commands
# that ignored KARR_CLAIM: a holder working under KARR_CLAIM had to repeat its
# name with --claim to archive or delete its own card -- although `karr move ID
# archived` under the same KARR_CLAIM went through -- and since k371 their
# activity-log entries fell back to the git identity instead of the claim name.
#
# What this pins (ADR 0005, amended by k373):
#
#   * KARR_CLAIM naming the holder lets archive/delete through without --claim,
#     and the log entry names the caller by that claim name;
#   * KARR_CLAIM naming someone else is refused as before;
#   * an explicit --claim still wins over KARR_CLAIM, both ways.

my $HOLDER   = 'agent-holder';
my $OTHER    = 'agent-other';
my $GIT_NAME = 'Test User';

sub _run_karr { return run_karr(@_) }

# Always a throwaway repo; never the developer's real board.
sub _setup_repo {
  my $repo = tempdir( CLEANUP => 1 );
  system( 'git', 'init', '-q', $repo ) == 0 or die 'git init failed';
  system( 'git', '-C', $repo, 'config', 'user.email', 'test@example.com' ) == 0
    or die 'git config failed';
  system( 'git', '-C', $repo, 'config', 'user.name', $GIT_NAME ) == 0
    or die 'git config failed';

  my $init = _run_karr( $repo, 'init', '--name', 'Ticket373 Board' );
  is( $init->{exit}, 0, 'setup: karr init' ) or diag $init->{stderr};

  for my $n ( 1 .. 6 ) {
    my $rv = _run_karr( $repo, 'create', "Card $n" );
    is( $rv->{exit}, 0, "setup: card $n created" ) or diag $rv->{stderr};
  }
  my $mv = _run_karr( $repo, 'move', '1,2,3,4,5,6', 'in-progress', '--claim',
    $HOLDER );
  is( $mv->{exit}, 0, 'setup: all six held by the holder' ) or diag $mv->{stderr};
  return $repo;
}

sub _task {
  my ( $repo, $id ) = @_;
  return App::karr::Git->new( dir => $repo )->load_task_ref($id);
}

# The agent field of the last entry for ($action, $id).
sub _logged_agent {
  my ( $repo, $action, $id ) = @_;
  my $log = App::karr::ActivityLog->new(
    git  => App::karr::Git->new( dir => $repo ),
    role => 'user',
  );
  my @hits = grep { $_->{action} eq $action && $_->{task_id} == $id }
    $log->entries;
  return @hits ? $hits[-1]{agent} : undef;
}

my $REFUSED = qr/Task \d+ is claimed by \Q$HOLDER\E/;

delete local $ENV{KARR_ROLE};

my $repo = _setup_repo();

subtest 'KARR_CLAIM names someone else: archive and delete refused' => sub {
  local $ENV{KARR_CLAIM} = $OTHER;

  my $a = _run_karr( $repo, 'archive', '1' );
  is( $a->{exit}, 1, 'archive is refused' );
  like( $a->{stderr}, $REFUSED, '...naming the holder' );
  is( _task( $repo, 1 )->status, 'in-progress', 'card 1 is not archived' );

  my $d = _run_karr( $repo, 'delete', '2', '--yes' );
  is( $d->{exit}, 1, 'delete is refused' );
  like( $d->{stderr}, $REFUSED, '...naming the holder' );
  ok( _task( $repo, 2 ), 'card 2 still exists' );
};

subtest 'KARR_CLAIM names the holder: archive goes through, logged as it' => sub {
  local $ENV{KARR_CLAIM} = $HOLDER;

  my $a = _run_karr( $repo, 'archive', '1' );
  is( $a->{exit}, 0, 'archive succeeds without --claim' ) or diag $a->{stderr};
  is( _task( $repo, 1 )->status, 'archived', 'card 1 is archived' );
  is( _task( $repo, 1 )->claimed_by, $HOLDER,
    'the claim is not re-stamped, it stays as provenance' );
  is( _logged_agent( $repo, 'archive', 1 ), $HOLDER,
    'the log names the caller by its KARR_CLAIM, not the git identity' );
};

subtest 'KARR_CLAIM names the holder: delete goes through, logged as it' => sub {
  local $ENV{KARR_CLAIM} = $HOLDER;

  my $d = _run_karr( $repo, 'delete', '2', '--yes' );
  is( $d->{exit}, 0, 'delete succeeds without --claim' ) or diag $d->{stderr};
  ok( !_task( $repo, 2 ), 'card 2 is gone' );
  is( _logged_agent( $repo, 'delete', 2 ), $HOLDER,
    'the log names the caller by its KARR_CLAIM, not the git identity' );
};

subtest 'an explicit --claim wins over KARR_CLAIM' => sub {
  {
    local $ENV{KARR_CLAIM} = $HOLDER;
    my $a = _run_karr( $repo, 'archive', '3', '--claim', $OTHER );
    is( $a->{exit}, 1, 'archive --claim OTHER under KARR_CLAIM=HOLDER refused' );
    like( $a->{stderr}, $REFUSED, '...naming the holder' );
    my $d = _run_karr( $repo, 'delete', '4', '--yes', '--claim', $OTHER );
    is( $d->{exit}, 1, 'delete --claim OTHER under KARR_CLAIM=HOLDER refused' );
    ok( _task( $repo, 4 ), 'card 4 still exists' );
  }
  {
    local $ENV{KARR_CLAIM} = $OTHER;
    my $a = _run_karr( $repo, 'archive', '5', '--claim', $HOLDER );
    is( $a->{exit}, 0, 'archive --claim HOLDER under KARR_CLAIM=OTHER succeeds' )
      or diag $a->{stderr};
    is( _logged_agent( $repo, 'archive', 5 ), $HOLDER,
      'the log names the explicit --claim' );
    my $d = _run_karr( $repo, 'delete', '6', '--yes', '--claim', $HOLDER );
    is( $d->{exit}, 0, 'delete --claim HOLDER under KARR_CLAIM=OTHER succeeds' )
      or diag $d->{stderr};
    is( _logged_agent( $repo, 'delete', 6 ), $HOLDER,
      'the log names the explicit --claim' );
  }
};

done_testing;
