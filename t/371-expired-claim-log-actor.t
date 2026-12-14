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
use JSON::MaybeXS qw( decode_json );

# Ticket k371. On a card whose claim has expired, `karr edit ID -a note` run
# with no --claim and no KARR_CLAIM printed "overriding the expired claim held
# by HOLDER", left claimed_by/claimed_at on HOLDER -- and wrote the activity-log
# entry under HOLDER as well, a name that did not make the edit.
#
# The semantics this pins:
#
#   * the claim on the card changes hands only when the command writes a claim
#     name of its own (--claim, or KARR_CLAIM where it applies, ADR 0005). With
#     no name there is nothing to take it over under, so the expired claim
#     stays where it is -- the same thing `move ID done` and `archive` do;
#
#   * the warning says which of the two happened: a takeover is "overriding the
#     expired claim held by HOLDER", a step-over that leaves the claim in place
#     says that as well, "...; the claim stays on the card";
#
#   * the activity log names the caller -- --claim, else KARR_CLAIM, else the
#     git identity -- and never the card's holder
#     (App::karr::Role::BoardAccess/log_agent).

my $HOLDER   = 'agent-holder';
my $TAKEOVER = 'agent-takeover';
my $GIT_NAME = 'Test User';

sub _run_karr { return run_karr(@_) }

# Always a throwaway repo; never the developer's real board.
sub _setup_repo {
  my (%opt) = @_;
  my $repo = tempdir( CLEANUP => 1 );
  system( 'git', 'init', '-q', $repo ) == 0 or die 'git init failed';
  system( 'git', '-C', $repo, 'config', 'user.email', 'test@example.com' ) == 0
    or die 'git config failed';
  system( 'git', '-C', $repo, 'config', 'user.name', $GIT_NAME ) == 0
    or die 'git config failed';

  my $init = _run_karr( $repo, 'init', '--name', 'Ticket371 Board' );
  is( $init->{exit}, 0, 'karr init succeeds' ) or diag $init->{stderr};

  my $cfg = _run_karr( $repo, 'config', 'set', 'claim_timeout', '1s' );
  is( $cfg->{exit}, 0, 'claim_timeout set to 1s' ) or diag $cfg->{stderr};

  for my $n ( 1 .. $opt{tasks} ) {
    my $rv = _run_karr( $repo, 'create', "Task $n" );
    is( $rv->{exit}, 0, "task $n created" ) or diag $rv->{stderr};
  }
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

my $OVERRIDE = qr/task (\d+): overriding the expired claim held by \Q$HOLDER\E/;
my $STAYS    = qr/the claim stays on the card/;

delete local $ENV{KARR_ROLE};

my $repo = _setup_repo( tasks => 6 );

# 1-4 and 6 are being worked, 5 sits in todo; all six held by the holder.
my $claim = _run_karr( $repo, 'move', '1,2,3,4,6', 'in-progress', '--claim',
  $HOLDER );
is( $claim->{exit}, 0, 'tasks 1-4 and 6 claimed in in-progress' )
  or diag $claim->{stderr};
my $todo = _run_karr( $repo, 'move', '5', 'todo', '--claim', $HOLDER );
is( $todo->{exit}, 0, 'task 5 claimed in todo' ) or diag $todo->{stderr};

my %stamp = map { $_ => _task( $repo, $_ )->claimed_at } 1 .. 5;

# One wait for the whole file: every claim above is expired after it.
sleep 2;

subtest 'edit -t -a with no claimant: claim kept, said so, logged as the caller' => sub {
  my $r = _run_karr( $repo, 'edit', '1', '-t', '-a', 'a note' );
  is( $r->{exit}, 0, 'the edit goes through' ) or diag $r->{stderr};

  like( $r->{stderr}, $OVERRIDE, 'the step-over is still announced (#177)' );
  like( $r->{stderr}, $STAYS,
    '...and says the claim was left in place, not taken over' );

  my $task = _task( $repo, 1 );
  is( $task->claimed_by, $HOLDER, 'claimed_by is still the holder' );
  is( $task->claimed_at, $stamp{1}, 'claimed_at is untouched' );

  is( _logged_agent( $repo, 'edit', 1 ), $GIT_NAME,
    'the log names the git identity that made the edit, not the holder' );
};

subtest 'edit --block with no claimant: the same three answers' => sub {
  my $r = _run_karr( $repo, 'edit', '2', '--block', 'waiting' );
  is( $r->{exit}, 0, 'the edit goes through' ) or diag $r->{stderr};
  like( $r->{stderr}, $OVERRIDE, 'the step-over is announced' );
  like( $r->{stderr}, $STAYS, '...as one that leaves the claim in place' );

  my $task = _task( $repo, 2 );
  is( $task->claimed_by, $HOLDER, 'claimed_by is still the holder' );
  is( $task->claimed_at, $stamp{2}, 'claimed_at is untouched' );
  is( _logged_agent( $repo, 'edit', 2 ), $GIT_NAME,
    'the log names the git identity, not the holder' );
};

subtest 'edit under KARR_CLAIM in a require_claim column takes the claim over' => sub {
  local $ENV{KARR_CLAIM} = $TAKEOVER;
  my $r = _run_karr( $repo, 'edit', '3', '-a', 'taking over' );
  is( $r->{exit}, 0, 'the edit goes through' ) or diag $r->{stderr};
  like( $r->{stderr}, $OVERRIDE, 'the takeover is announced' );
  unlike( $r->{stderr}, $STAYS, '...as a takeover: the claim did change hands' );

  is( _task( $repo, 3 )->claimed_by, $TAKEOVER, 'the card changed hands' );
  is( _logged_agent( $repo, 'edit', 3 ), $TAKEOVER,
    'the log names the new holder, the name that made the edit' );
};

subtest 'edit under KARR_CLAIM in todo: claim kept (k303), logged as the caller' => sub {
  local $ENV{KARR_CLAIM} = $TAKEOVER;
  my $r = _run_karr( $repo, 'edit', '5', '-a', 'a note in todo' );
  is( $r->{exit}, 0, 'the edit goes through' ) or diag $r->{stderr};
  like( $r->{stderr}, $STAYS,
    'todo takes no claim from the environment, and the warning says so' );

  is( _task( $repo, 5 )->claimed_by, $HOLDER, 'claimed_by is still the holder' );
  is( _logged_agent( $repo, 'edit', 5 ), $TAKEOVER,
    'the log names the caller by its KARR_CLAIM, not the holder' );
};

subtest 'move into the terminal status with no claimant: same rule as edit' => sub {
  my $r = _run_karr( $repo, 'move', '4', 'done' );
  is( $r->{exit}, 0, 'the move goes through' ) or diag $r->{stderr};
  like( $r->{stderr}, $OVERRIDE, 'the step-over is announced' );
  like( $r->{stderr}, $STAYS, '...as one that leaves the claim in place' );

  is( _task( $repo, 4 )->claimed_by, $HOLDER,
    'claimed_by stays, as provenance on a finished card' );
  is( _logged_agent( $repo, 'move', 4 ), $GIT_NAME,
    'the log names the git identity that moved it, not the holder' );
};

subtest '--json carries which outcome it was' => sub {
  my $kept = _run_karr( $repo, 'edit', '6', '-a', 'note', '--json' );
  is( $kept->{exit}, 0, 'the edit goes through' ) or diag $kept->{stderr};
  unlike( $kept->{stderr}, qr/expired claim/, 'nothing on STDERR under --json' );
  my $data = decode_json( $kept->{stdout} );
  is( $data->{expired_claim}{held_by}, $HOLDER, 'the pair names the holder' );
  ok( $data->{expired_claim}{kept}, 'kept is true: the claim stayed' );

  local $ENV{KARR_CLAIM} = $TAKEOVER;
  my $taken = _run_karr( $repo, 'edit', '6', '-a', 'mine now', '--json' );
  is( $taken->{exit}, 0, 'the takeover goes through' ) or diag $taken->{stderr};
  my $took = decode_json( $taken->{stdout} );
  ok( !$took->{expired_claim}{kept}, 'kept is false: the claim changed hands' );
  ok( exists $took->{expired_claim}{kept}, '...and present, not just absent' );
};

done_testing;
