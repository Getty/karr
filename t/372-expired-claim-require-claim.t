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
use JSON::MaybeXS qw( decode_json );

# Ticket k372. On a default board, `karr move ID review` with neither --claim
# nor KARR_CLAIM let the card's *expired* claim satisfy require_claim: the card
# landed in a column the board says needs an owner, held by a lease that had
# already run out.
#
# The semantics this pins:
#
#   * an expired claim does not satisfy require_claim. A move (or edit
#     --status) into a require_claim column that names nobody is refused, exit
#     1, with the require_claim refusal's first words, the expired holder named
#     and both ways to claim under one's own name;
#
#   * the refused card is not touched: status, claimed_by and claimed_at stay;
#
#   * a name of one's own -- --claim, or KARR_CLAIM -- takes the expired claim
#     over and the move goes through, as before;
#
#   * staying in the column is not landing in it: a note on such a card with
#     no name still goes through and keeps the claim (k371).

my $HOLDER   = 'agent-holder';
my $TAKEOVER = 'agent-takeover';

sub _run_karr { return run_karr(@_) }

# Always a throwaway repo; never the developer's real board.
sub _setup_repo {
  my (%opt) = @_;
  my $repo = tempdir( CLEANUP => 1 );
  system( 'git', 'init', '-q', $repo ) == 0 or die 'git init failed';
  system( 'git', '-C', $repo, 'config', 'user.email', 'test@example.com' ) == 0
    or die 'git config failed';
  system( 'git', '-C', $repo, 'config', 'user.name', 'Test User' ) == 0
    or die 'git config failed';

  my $init = _run_karr( $repo, 'init', '--name', 'Ticket372 Board' );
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

delete local $ENV{KARR_CLAIM};

my $repo = _setup_repo( tasks => 7 );

# 1, 3, 4, 5, 6, 7 are being worked; 2 sits in todo. All held by the holder.
my $claim = _run_karr( $repo, 'move', '1,3,4,5,6,7', 'in-progress', '--claim',
  $HOLDER );
is( $claim->{exit}, 0, 'tasks claimed in in-progress' ) or diag $claim->{stderr};
my $todo = _run_karr( $repo, 'move', '2', 'todo', '--claim', $HOLDER );
is( $todo->{exit}, 0, 'task 2 claimed in todo' ) or diag $todo->{stderr};

my %stamp = map { $_ => _task( $repo, $_ )->claimed_at } 1 .. 7;

# One wait for the whole file: every claim above is expired after it.
sleep 2;

# The refusal's shape, shared by every no-name case below.
sub _refused_like {
  my ( $r, $id, $status, $hint ) = @_;
  is( $r->{exit}, 1, 'refused with exit 1, like the require_claim refusal' )
    or diag $r->{stdout} . $r->{stderr};
  like( $r->{stderr}, qr/Status '\Q$status\E' requires a claim/,
    '...in the require_claim refusal\'s words' );
  like( $r->{stderr}, qr/held by \Q$HOLDER\E has expired/,
    '...naming the expired holder' );
  like( $r->{stderr}, qr/KARR_CLAIM is unset/, '...and the unset KARR_CLAIM' );
  like( $r->{stderr}, qr/^  export KARR_CLAIM=\$\(karr agent-name\)/m,
    '...with the once-per-session way to claim' );
  # Under the export line, as in the require_claim refusal; the batch summary
  # ("1 of 1 ids failed") follows it.
  like( $r->{stderr}, qr/^  export KARR_CLAIM=[^\n]*\n\Q  karr $hint\E$/m,
    '...and the invocation that would have worked right under it' );

  my $task = _task( $repo, $id );
  is( $task->claimed_by, $HOLDER,      'claimed_by is untouched' );
  is( $task->claimed_at, $stamp{$id},  'claimed_at is untouched' );
  return $task;
}

subtest 'move into review with no name: refused, card untouched' => sub {
  my $r = _run_karr( $repo, 'move', '1', 'review' );
  my $task = _refused_like( $r, 1, 'review', 'move 1 review --claim NAME' );
  is( $task->status, 'in-progress', 'the card did not move' );
};

subtest 'move from todo into in-progress with no name: refused' => sub {
  my $r = _run_karr( $repo, 'move', '2', 'in-progress' );
  my $task = _refused_like( $r, 2, 'in-progress',
    'move 2 in-progress --claim NAME' );
  is( $task->status, 'todo', 'the card did not move' );
};

subtest 'edit --status review with no name: the same refusal' => sub {
  my $r = _run_karr( $repo, 'edit', '3', '--status', 'review' );
  my $task = _refused_like( $r, 3, 'review',
    'edit 3 --status review --claim NAME' );
  is( $task->status, 'in-progress', 'the card did not move' );
};

subtest '--json: one error line naming the holder' => sub {
  my $r = _run_karr( $repo, 'move', '4', 'review', '--json' );
  is( $r->{exit}, 1, 'refused with exit 1' ) or diag $r->{stderr};
  my $data = decode_json( $r->{stdout} );
  my ($entry) = ref $data eq 'ARRAY' ? @$data : ($data);
  is( $entry->{id}, 4, 'the failure names the card' );
  like( $entry->{error}, qr/\AStatus 'review' requires a claim; .*\Q$HOLDER\E has expired/,
    'the error field is the first line, holder included' );
  unlike( $entry->{error}, qr/\n/, '...and stays one line' );
  is( _task( $repo, 4 )->status, 'in-progress', 'the card did not move' );
};

subtest 'move into review with --claim: takes the expired claim over' => sub {
  my $r = _run_karr( $repo, 'move', '5', 'review', '--claim', $TAKEOVER );
  is( $r->{exit}, 0, 'the move goes through' ) or diag $r->{stderr};
  like( $r->{stderr}, qr/overriding the expired claim held by \Q$HOLDER\E/,
    'the takeover is announced (#177)' );
  unlike( $r->{stderr}, qr/the claim stays on the card/, '...as a takeover' );
  my $task = _task( $repo, 5 );
  is( $task->status,     'review',  'the card is in review' );
  is( $task->claimed_by, $TAKEOVER, '...held by the name that moved it' );
};

subtest 'move into review under KARR_CLAIM: takes the expired claim over' => sub {
  local $ENV{KARR_CLAIM} = $TAKEOVER;
  my $r = _run_karr( $repo, 'move', '6', 'review' );
  is( $r->{exit}, 0, 'the move goes through' ) or diag $r->{stderr};
  my $task = _task( $repo, 6 );
  is( $task->status,     'review',  'the card is in review' );
  is( $task->claimed_by, $TAKEOVER, '...held by the KARR_CLAIM name' );
};

subtest 'a note with no name stays allowed: the card is not landing anywhere' => sub {
  my $r = _run_karr( $repo, 'edit', '7', '-a', 'a note' );
  is( $r->{exit}, 0, 'the edit goes through (k371)' ) or diag $r->{stderr};
  is( _task( $repo, 7 )->claimed_by, $HOLDER, 'the expired claim stays' );
};

done_testing;
