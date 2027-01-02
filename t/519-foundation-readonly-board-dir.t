#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
# A t/lib helper before any App::karr module (k402): the guard and the
# retry-pause override only reach code compiled after them.
use TestGit qw( require_git_c );
require_git_c();

use Path::Tiny qw( path tempdir );
use YAML::XS ();

use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;

# Ticket k519: a board directory the process may not write.
#
# The board lock is a file in the board's directory. Where that directory is
# read-only for the process, the file cannot be created, and one a former run
# left there cannot be removed. Two things went wrong with that:
#
#   1. A lock that could not be written counted as one somebody holds: a shell
#      step waited for "the board lock is held", a ticket step and the drain
#      for one that is "contended" -- the drain without a word on any
#      terminal.
#   2. A lock that could not be removed threw out of the release. In a shell
#      step nothing catches there: the chain tick ended with exit 1, the step
#      stayed `running` under a run that was gone, and the steps of the other
#      boards were not looked at. In a ticket step and in the drain it took
#      the place of whatever the run itself had to say.
#
# Now the first is the board's own problem, named the way a .karr that does
# not load is (k444, k513): the file and the system's reason on STDERR, the
# file by its name in what a chain step stores (k512, k516), the board skipped
# for the tick. And the second is a sentence on STDERR: the flock is the lock,
# it is dropped, and the file that stays is nobody's.
#
# Throwaway repositories, and commands that are `echo`. No real agent is
# started.

plan skip_all => 'root writes a directory whatever its mode says' if $> == 0;

my @KEEP;      # Path::Tiny tempdirs vanish with their object; hold them
my @CLOSED;    # the directories made read-only, to be opened again

# A directory that is still read-only cannot be cleaned up. Opened again at
# the end of every scene, and here for a scene that died on the way.
sub open_all { chmod 0755, "$_" for splice @CLOSED }
END { open_all() }

sub close_dir {
  my ( $dir ) = @_;
  chmod 0555, "$dir" or die "chmod $dir: $!";
  push @CLOSED, $dir;
  return;
}

{
  # The mode has to mean something here: not under a capability that writes
  # anyway, not on a filesystem that keeps no modes.
  my $probe = tempdir( CLEANUP => 1 );
  close_dir($probe);
  my $wrote = open my $fh, '>', "$probe/probe";
  close $fh if $wrote;
  open_all();
  plan skip_all => 'a directory without write permission can be written here'
    if $wrote;
}

sub make_board {
  my $repo = tempdir( CLEANUP => 1 );
  push @KEEP, $repo;
  system( 'git', '-C', "$repo", 'init', '-q' ) == 0                          or die 'git init';
  system( 'git', '-C', "$repo", 'config', 'user.email', 'a@b.invalid' ) == 0 or die;
  system( 'git', '-C', "$repo", 'config', 'user.name', 'T' ) == 0            or die;
  my $store = App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$repo" ) );
  $store->save_task( App::karr::Task->new(
    id     => $store->allocate_next_id,
    status => 'todo',
    title  => 'tidy the parser',
  ) );
  return $repo;
}

# Two boards with an agent each: `a` is the one whose directory is closed,
# `b` the sound one beside it. What a former run left in `a` is named.
sub scene {
  my ( @left ) = @_;
  my ( $a, $b ) = ( make_board(), make_board() );
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my %s = ( a => $a, b => $b, dir => $dir,
    runs_a => $dir->child('a.txt'), runs_b => $dir->child('b.txt'),
    lock   => $a->child('.karr.lock') );
  $a->child('.karr')->spew_utf8("command: echo run >> '$s{runs_a}'\nmax_runtime: 60\n");
  $b->child('.karr')->spew_utf8("command: echo run >> '$s{runs_b}'\nmax_runtime: 60\n");
  $a->child($_)->spew_utf8('') for @left;
  close_dir($a);
  return \%s;
}

# The same two boards as the two steps of a chain, the closed one first.
sub chain_scene {
  my ( $kind, @left ) = @_;
  my $s = scene(@left);
  $s->{hub} = make_board();
  chain_store( $s->{hub} )->write_chain( [ map { {
    id => $_->[0], repo => "$_->[1]", kind => $kind,
    ( $kind eq 'ticket' ? ( ticket => 1 ) : ( command => "echo run >> '$_->[2]'" ) ),
  } } [ 1, $s->{a}, $s->{runs_a} ], [ 2, $s->{b}, $s->{runs_b} ] ] );
  return $s;
}

sub chain_store {
  my ( $hub ) = @_;
  return App::karr::Foundation::ChainStore->new(
    git => App::karr::Git->new( dir => "$hub" ) );
}

# ( result, what it died of or '', everything warned, everything printed )
sub capture {
  my ( $code ) = @_;
  my @warned;
  my $file = Path::Tiny->tempfile;
  open my $save, '>&', \*STDOUT or die "dup stdout: $!";
  open STDOUT, '>', "$file"      or die "redirect stdout: $!";
  my ( $res, $err );
  {
    local $SIG{__WARN__} = sub { push @warned, @_ };
    $res = eval { $code->() };
    $err = $@;
  }
  open STDOUT, '>&', $save or die "restore stdout: $!";
  close $save;
  return ( $res, "$err", join( '', @warned ), $file->slurp_utf8 );
}

# One ordinary tick over both boards.
sub tick {
  my ( $s ) = @_;
  my $cfg = $s->{dir}->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( { dirs => [ "$s->{a}", "$s->{b}" ] } ) );
  return capture( sub { App::karr::Foundation->new( config => "$cfg" )->run } );
}

# One chain tick.
sub chain_tick {
  my ( $s ) = @_;
  return capture( sub {
    App::karr::Foundation->new( _config_data => { hub => "$s->{hub}" } )->run('chain');
  } );
}

sub runs_of {
  my ( $file ) = @_;
  return 0 unless $file->exists;
  return scalar( () = $file->slurp_utf8 =~ /^run$/mg );
}

# Everything the chain keeps, which is everything that is pushed.
sub stored {
  my ( $s ) = @_;
  my $store = chain_store( $s->{hub} );
  return YAML::XS::Dump( [ $store->step(1), $store->step(2),
    map { $store->run_entries($_) } $store->run_ids ] );
}

sub lines_about {
  my ( $warned, $what ) = @_;
  return grep { /$what/ } split /^/, $warned;
}

# The system's own words for the failure: no path, no call.
my $ERRNO = qr/[^\/()\n]+/;

my $UNSAID = 'an error on the machine that ran the tick; its output has the text';

# ---------------------------------------------------------------------------
# The lock itself
# ---------------------------------------------------------------------------

subtest 'a lock that cannot be written is not one that is held' => sub {
  my $s = scene();
  my $f = App::karr::Foundation->new( _config_data => {} );

  my $problem;
  ok !$f->_acquire_lock( $s->{a}, problem => \$problem ), 'the lock is not taken';
  like $problem // '', qr/\A\Q$s->{lock}\E cannot be written: $ERRNO\z/,
    'and the caller is told the file and the system reason';
  ok !$f->_acquire_lock( $s->{a} ), 'a caller that does not ask gets the no alone';

  # Control: a lock somebody holds is a no with no problem in it.
  my $holder = App::karr::Foundation->new( _config_data => {} );
  ok $holder->_acquire_lock( $s->{b} ), 'control: another tick holds the sound board';
  my $held;
  ok !$f->_acquire_lock( $s->{b}, problem => \$held ), 'which is not taken either';
  is $held, undef, 'and that is no problem of the file';
  $holder->_release_lock( $s->{b} );
  open_all();
};

subtest 'a lock that cannot be removed is released all the same' => sub {
  my $s = scene('.karr.lock');
  my $f = App::karr::Foundation->new( _config_data => {} );
  ok $f->_acquire_lock( $s->{a} ), 'the file a former run left can be locked';

  my ( undef, $died, $warned ) = capture( sub { $f->_release_lock( $s->{a} ) } );
  is $died, '', 'the release does not throw';
  my @lines = lines_about( $warned, qr/\Q$s->{lock}\E/ );
  is scalar @lines, 1, 'it says one line' or diag $warned;
  like $lines[0] // '',
    qr/\Akarr-foundation: cannot remove \Q$s->{lock}\E: $ERRNO -- the lock is released, the file stays\n\z/,
    'naming the file, the system reason and what was made of it';
  ok $s->{lock}->exists, 'the file is still there';
  ok !$f->_lock_held( $s->{a} ), 'and nobody holds it';

  my $next = App::karr::Foundation->new( _config_data => {} );
  ok $next->_acquire_lock( $s->{a} ), 'the next tick takes the board';
  capture( sub { $next->_release_lock( $s->{a} ) } );
  open_all();
};

# ---------------------------------------------------------------------------
# A shell step
# ---------------------------------------------------------------------------

subtest 'shell step: a lock that cannot be written leaves the step pending, named' => sub {
  my $s = chain_scene('shell');
  my ( $exit, $died, $warned, $out ) = chain_tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';

  my $step = chain_store( $s->{hub} )->step(1);
  is $step->{state}, 'pending', 'the step waits';
  like $step->{result}{detail} // '', qr/\A\.karr\.lock cannot be written: $ERRNO\z/,
    'for the file by its name and the system reason';
  unlike stored($s), qr/\Q$s->{a}\E\/\.karr\.lock/, 'and nothing stored says where it lies here';
  my @lines = lines_about( $warned, qr/\Q$s->{lock}\E/ );
  is scalar @lines, 1, 'the terminal is told once' or diag $warned;
  like $lines[0] // '',
    qr/\Akarr-foundation: \Q$s->{lock}\E cannot be written: $ERRNO -- board skipped\n\z/,
    'with the file and the system reason';
  is runs_of( $s->{runs_a} ), 0, 'the command is not run';

  is chain_store( $s->{hub} )->step(2)->{state}, 'done', 'the step on the sound board is done';
  is runs_of( $s->{runs_b} ), 1, 'its command ran';
  open_all();
};

subtest 'shell step: a lock that cannot be removed does not end the tick' => sub {
  # The log is there as well, so the command is started.
  my $s = chain_scene( 'shell', '.karr.lock', '.karr.log' );
  my ( $exit, $died, $warned, $out ) = chain_tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';

  my $step = chain_store( $s->{hub} )->step(1);
  is runs_of( $s->{runs_a} ), 1, 'the command ran';
  is $step->{state}, 'done', 'and the step is what the command made of it';
  is $step->{result}{detail}, 'exit=0', 'with the detail of a command that ran';
  like $warned,
    qr/^karr-foundation: cannot remove \Q$s->{lock}\E: $ERRNO -- the lock is released, the file stays$/m,
    'the terminal is told about the file';
  unlike stored($s), qr/\Q$s->{a}\E\/\.karr/, 'and nothing stored names it';
  ok !App::karr::Foundation->new( _config_data => {} )->_lock_held( $s->{a} ),
    'nobody holds the board';

  is chain_store( $s->{hub} )->step(2)->{state}, 'done', 'the step on the sound board is done';
  is runs_of( $s->{runs_b} ), 1, 'its command ran';
  open_all();
};

subtest 'shell step: a run that could not be set up under such a lock fails as one' => sub {
  # What k519 was measured on: the lock of a former run and nothing else, so
  # the runner cannot open the board log (k443) and the lock cannot be removed.
  my $s = chain_scene( 'shell', '.karr.lock' );
  my ( $exit, $died, $warned, $out ) = chain_tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';

  my $step = chain_store( $s->{hub} )->step(1);
  is $step->{state}, 'failed', 'the step failed';
  is $step->{result}{detail}, "exit=-1: $UNSAID", 'with the fixed reason of k516';
  is runs_of( $s->{runs_a} ), 0, 'the command never ran';
  like $warned, qr/^karr-foundation: error in \Q$s->{a}\E: .*\.karr\.log/m,
    'the terminal has the text';
  like $warned, qr/^karr-foundation: cannot remove \Q$s->{lock}\E: $ERRNO -- /m,
    'and the line about the lock file';
  unlike stored($s), qr/\Q$s->{a}\E\/\.karr/, 'nothing stored names either file';

  is chain_store( $s->{hub} )->step(2)->{state}, 'done', 'the step on the sound board is done';
  is runs_of( $s->{runs_b} ), 1, 'its command ran';
  open_all();
};

# ---------------------------------------------------------------------------
# A ticket step
# ---------------------------------------------------------------------------

subtest 'ticket step: a lock that cannot be written leaves the step pending, named' => sub {
  my $s = chain_scene('ticket');
  my ( $exit, $died, $warned, $out ) = chain_tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';

  my $step = chain_store( $s->{hub} )->step(1);
  is $step->{state}, 'pending', 'the step waits';
  like $step->{result}{detail} // '',
    qr/\Aboard skipped: \.karr\.lock cannot be written: $ERRNO\z/,
    'for the file by its name and the system reason';
  unlike stored($s), qr/\Q$s->{a}\E\/\.karr\.lock/, 'and nothing stored says where it lies here';
  my @lines = lines_about( $warned, qr/\Q$s->{lock}\E/ );
  is scalar @lines, 1, 'the terminal is told once' or diag $warned;
  like $lines[0] // '',
    qr/\Akarr-foundation: \Q$s->{lock}\E cannot be written: $ERRNO -- board skipped\n\z/,
    'with the file and the system reason';
  is runs_of( $s->{runs_a} ), 0, 'no agent is started';

  is runs_of( $s->{runs_b} ), 1, 'the agent of the sound board ran';
  open_all();
};

subtest 'ticket step: a lock that cannot be removed does not end the tick' => sub {
  my $s = chain_scene( 'ticket', '.karr.lock', '.karr.log' );
  my ( $exit, $died, $warned, $out ) = chain_tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';

  isnt chain_store( $s->{hub} )->step(1)->{state}, 'running',
    'the step is not left running';
  like $warned,
    qr/^karr-foundation: cannot remove \Q$s->{lock}\E: $ERRNO -- the lock is released, the file stays$/m,
    'the terminal is told about the file';
  unlike stored($s), qr/\Q$s->{a}\E\/\.karr/, 'and nothing stored names it';
  ok !App::karr::Foundation->new( _config_data => {} )->_lock_held( $s->{a} ),
    'nobody holds the board';

  is runs_of( $s->{runs_b} ), 1, 'the agent of the sound board ran';
  open_all();
};

# ---------------------------------------------------------------------------
# An ordinary tick
# ---------------------------------------------------------------------------

subtest 'tick: a board whose lock cannot be written is skipped and named' => sub {
  my $s = scene();
  my ( $exit, $died, $warned ) = tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';
  is runs_of( $s->{runs_a} ), 0, 'no agent is started on the board';
  my @lines = lines_about( $warned, qr/\Q$s->{a}\E/ );
  is scalar @lines, 1, 'the terminal is told once' or diag $warned;
  like $lines[0] // '',
    qr/\Akarr-foundation: \Q$s->{lock}\E cannot be written: $ERRNO -- board skipped\n\z/,
    'with the file and the system reason';
  is runs_of( $s->{runs_b} ), 1, 'the sound board ran';

  open_all();
  ( $exit, $died, $warned ) = tick($s);
  is runs_of( $s->{runs_a} ), 1, 'once the directory can be written the board runs';
  unlike $warned, qr/\Q$s->{lock}\E/, 'with nothing said about the file';
  ok !$s->{lock}->exists, 'and the lock is gone with the run';
};

subtest 'tick: a lock that cannot be removed does not hide what the pass has to say' => sub {
  my $s = scene( '.karr.lock', '.karr.log' );
  my ( $exit, $died, $warned ) = tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';
  like $warned,
    qr/^karr-foundation: cannot remove \Q$s->{lock}\E: $ERRNO -- the lock is released, the file stays$/m,
    'the terminal is told about the lock file';
  # The state cannot be written into this directory either, and that is what
  # the pass has to say: the release used to throw over it. It was the error
  # of a run that had been started; since k527 it is found out before one is
  # (t/527-foundation-state-not-writable.t).
  like $warned,
    qr/^karr-foundation: \Q$s->{a}\E\/\.karr\.state cannot be written: $ERRNO -- board skipped$/m,
    'and about the state that cannot be written';
  is runs_of( $s->{runs_a} ), 0, 'so no agent is started on the board';
  ok !App::karr::Foundation->new( _config_data => {} )->_lock_held( $s->{a} ),
    'nobody holds the board';
  is runs_of( $s->{runs_b} ), 1, 'the sound board ran';
  open_all();
};

# ---------------------------------------------------------------------------
# The coordination agent, which runs under the hub's lock
# ---------------------------------------------------------------------------

# A hub with a coordination agent that is `echo`, its directory closed.
sub hub_scene {
  my ( @left ) = @_;
  my $hub = make_board();
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $runs = $dir->child('planner.txt');
  my $cfg  = $dir->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( { hub => "$hub", agents => { planner => {
    command => "echo run >> '$runs'", role => 'coordinator' } } } ) );
  $hub->child($_)->spew_utf8('') for @left;
  close_dir($hub);
  return { hub => $hub, runs => $runs, lock => $hub->child('.karr.lock'),
    f => App::karr::Foundation->new( config => "$cfg" ) };
}

# One call of the coordination agent for a deviation of its own.
my $DEVIATION = 0;
sub dispatch {
  my ( $s ) = @_;
  my $c = $s->{f}->_coordinator;
  $c->want( step => ++$DEVIATION, reason => 'a step went stale' )
    or die 'the coordination agent is not wanted';
  return capture( sub { $c->dispatch } );
}

subtest 'coordination agent: a hub lock that cannot be written is not a busy hub' => sub {
  my $s = hub_scene();
  my ( $ran, $died, $warned, $out ) = dispatch($s);
  is $died, '', 'the call does not die';
  ok !$ran, 'the agent is not called';
  is runs_of( $s->{runs} ), 0, 'and did not run';
  unlike $out, qr/is busy/, 'the hub is not called busy';
  like $warned,
    qr/^karr-foundation: the coordination agent 'planner' is wanted \(.*\) but not called: \Q$s->{lock}\E cannot be written: $ERRNO$/m,
    'the terminal has the file and the system reason';

  open_all();
  ( $ran, $died ) = dispatch($s);
  is runs_of( $s->{runs} ), 1, 'once the directory can be written it is called';
};

subtest 'coordination agent: a hub log that cannot be written does not end the tick' => sub {
  # The lock of a former run and no log: the call gets the lock and cannot
  # write its line into the hub log.
  my $s = hub_scene('.karr.lock');
  my ( $ran, $died, $warned, $out ) = dispatch($s);
  is $died, '', 'the call does not die';
  ok !$ran, 'the agent is not called';
  is runs_of( $s->{runs} ), 0, 'and did not run';
  like $warned,
    qr/^karr-foundation: the coordination agent failed to start: .*\.karr\.log/m,
    'the terminal has the reason';
  like $warned, qr/^karr-foundation: cannot remove \Q$s->{lock}\E: $ERRNO -- /m,
    'and the line about the lock file';
  ok !App::karr::Foundation->new( _config_data => {} )->_lock_held( $s->{hub} ),
    'nobody holds the hub';

  open_all();
  ( $ran, $died, $warned, $out ) = dispatch($s);
  unlike $out, qr/is busy/, 'the same process does not find its own hub busy';
  is runs_of( $s->{runs} ), 1, 'once the directory can be written it is called';
};

done_testing;
