#!/usr/bin/env perl
# Ticket k466. `karr pick` takes an expired claim over, the commonest way one
# changes hands, and said nothing about the previous holder: no STDERR line, no
# expired_claim pair under --json. It reports the takeover the way `karr move`
# does (k177), in the same words and the same shape.
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
use TestKarr qw( run_karr );    # its exit override precedes any App::karr module
require_git_c();

use File::Temp qw( tempdir );
use JSON::MaybeXS qw( decode_json );
use App::karr::Git;
use App::karr::ActivityLog;

delete local $ENV{KARR_ROLE};

my $HOLDER = 'agent-ghost';
my $ME     = 'agent-me';
my $STAMP  = '2020-01-01T00:00:00Z';
my $LINE   = "overriding the expired claim held by $HOLDER (claimed $STAMP)";

# Always a throwaway repo; never the developer's real board. Every card comes
# back in todo; the ids listed in `claimed` carry a claim from 2020.
sub setup_repo {
  my (%opt) = @_;
  my $repo = tempdir( CLEANUP => 1 );
  system( 'git', 'init', '-q', $repo ) == 0 or die 'git init failed';
  system( 'git', '-C', $repo, 'config', 'user.email', 'test@example.com' ) == 0
    or die 'git config failed';
  system( 'git', '-C', $repo, 'config', 'user.name', 'Test User' ) == 0
    or die 'git config failed';
  my @calls = ( [ 'init', '--name', 'Ticket466 Board' ] );
  push @calls, map { [ 'create', "Task $_", '--status', 'todo' ] }
    1 .. $opt{tasks};
  for my $call (@calls) {
    my $r = run_karr( $repo, @$call );
    die "setup @$call: $r->{stderr}" if $r->{exit};
  }
  my $git = App::karr::Git->new( dir => $repo );
  for my $id ( @{ $opt{claimed} || [] } ) {
    my $task = $git->load_task_ref($id);
    $task->claimed_by($HOLDER);
    $task->claimed_at($STAMP);
    $git->save_task_ref($task);
  }
  return $repo;
}

sub last_entry {
  my ($repo) = @_;
  my $log = App::karr::ActivityLog->new(
    git  => App::karr::Git->new( dir => $repo ),
    role => 'user',
  );
  my @entries = $log->entries;
  return $entries[-1];
}

subtest 'plain pick: the line move prints, and the log names the caller' => sub {
  my $repo = setup_repo( tasks => 2, claimed => [ 1, 2 ] );

  my $moved = run_karr( $repo, 'move', '2', 'in-progress', '--claim', $ME );
  is( $moved->{exit}, 0, 'move takes card 2 over' ) or diag $moved->{stderr};
  is( $moved->{stderr}, "Warning: task 2: $LINE\n", 'the line move prints' );
  my $move_entry = last_entry($repo);

  my $r = run_karr( $repo, 'pick', '--claim', $ME );
  is( $r->{exit}, 0, 'pick succeeds' ) or diag $r->{stderr};
  is( $r->{stderr}, "Warning: task 1: $LINE\n", 'pick prints the same line' );
  like( $r->{stdout}, qr/\APicked task 1: Task 1 \(claimed by $ME\)\n/,
    'STDOUT is what it was' );

  my $entry = last_entry($repo);
  is_deeply( [ sort keys %$entry ], [ sort keys %$move_entry ],
    'the log entry has the fields of the one move writes' );
  is( $entry->{agent},  $ME,    'logged under the caller' );
  is( $entry->{action}, 'pick', '...as a pick' );
  is( $entry->{detail}, 'todo', '...with the status' );
};

subtest '--json: the expired_claim pair move gives, nothing on STDERR' => sub {
  my $repo = setup_repo( tasks => 2, claimed => [ 1, 2 ] );

  my $moved = run_karr( $repo, 'move', '2', 'in-progress', '--claim', $ME,
    '--json' );
  is( $moved->{exit}, 0, 'move takes card 2 over' ) or diag $moved->{stderr};
  my $want = decode_json( $moved->{stdout} );
  $want = $want->[0] if ref $want eq 'ARRAY';

  my $r = run_karr( $repo, 'pick', '--claim', $ME, '--json' );
  is( $r->{exit},   0,  'pick succeeds' ) or diag $r->{stderr};
  is( $r->{stderr}, '', 'nothing on STDERR' );
  my $data = decode_json( $r->{stdout} );
  is( ref $data, 'HASH', 'one JSON object' );
  is( $data->{claimed_by}, $ME, 'the card as picked' );
  is_deeply( $data->{expired_claim}, $want->{expired_claim},
    'the same pair' );
  is( $data->{expired_claim}{held_by}, $HOLDER, '...naming the holder' );
};

subtest '--move STATUS reports it too, as text and as JSON' => sub {
  my $repo = setup_repo( tasks => 2, claimed => [ 1, 2 ] );

  my $r = run_karr( $repo, 'pick', '--claim', $ME, '--move', 'in-progress' );
  is( $r->{exit}, 0, 'pick --move succeeds' ) or diag $r->{stderr};
  is( $r->{stderr}, "Warning: task 1: $LINE\n", 'the same line' );
  like( $r->{stdout}, qr/^Status: in-progress \|/m, 'moved' );
  is( last_entry($repo)->{detail}, 'in-progress', 'logged with the new status' );

  my $json = run_karr( $repo, 'pick', '--claim', $ME, '--move', 'in-progress',
    '--json' );
  is( $json->{exit},   0,  'pick --move --json succeeds' );
  is( $json->{stderr}, '', 'nothing on STDERR' );
  is( decode_json( $json->{stdout} )->{expired_claim}{held_by}, $HOLDER,
    'the pair names the holder' );
};

subtest '--compact keeps STDOUT one line; --quiet silences the warning' => sub {
  my $repo = setup_repo( tasks => 2, claimed => [ 1, 2 ] );

  my $r = run_karr( $repo, 'pick', '--claim', $ME, '--compact' );
  is( $r->{exit}, 0, 'pick --compact succeeds' ) or diag $r->{stderr};
  is( $r->{stdout}, "Picked task 1: Task 1 (claimed by $ME)\n", 'one line' );
  is( $r->{stderr}, "Warning: task 1: $LINE\n", 'the warning on STDERR' );

  my $quiet = run_karr( $repo, 'pick', '--claim', $ME, '--quiet' );
  is( $quiet->{exit},   0,  'pick --quiet succeeds' ) or diag $quiet->{stderr};
  is( $quiet->{stderr}, '', 'no warning' );
};

subtest 'a free card and an own expired claim: nothing to report' => sub {
  my $repo = setup_repo( tasks => 1 );
  my $free = run_karr( $repo, 'pick', '--claim', $ME, '--json' );
  is( $free->{exit},   0,  'pick of a free card succeeds' );
  is( $free->{stderr}, '', 'nothing on STDERR' );
  ok( !exists decode_json( $free->{stdout} )->{expired_claim}, 'no key' );

  my $own = setup_repo( tasks => 1, claimed => [1] );
  my $r = run_karr( $own, 'pick', '--claim', $HOLDER );
  is( $r->{exit},   0,  'the holder picks its own card again' );
  is( $r->{stderr}, '', 'no warning about itself, as with move' );
};

done_testing;
