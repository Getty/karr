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

# Ticket k527: a board whose .karr.state cannot be written.
#
# .karr.state is written by replacing it: a new file beside it, renamed over
# it. That needs the board's directory. Where the directory is read-only for
# the process and a former run left its .karr.lock and .karr.log there, both
# of which are written in place, the lock was taken (k519), the agent started,
# and what its run had to leave behind -- the cooldown, the attempt and stall
# counters, the board's fingerprint -- could not be written. So nothing held
# the next tick back: the agent ran again on every tick, a ticket step of a
# chain stayed `pending` for ever, and the auto-block, which counts attempts,
# never came.
#
# Now the state is written once before the agent starts, under the board's
# lock and as it is. Where that fails, the board is named and skipped the way
# one with a state that cannot be read is (k513): the file and the system's
# reason on STDERR, the file by its name in what a chain step stores (k512,
# k516).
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

# A state written by hand: a rewrite through the JSON encoder would not leave
# these bytes as they are.
my $STATE = qq[{ "on_drained_hash" : "abc",\n  "cooldown_level" : 0 }\n];

# What a former run left in a directory that is closed afterwards: its lock
# and its log, which are written in place, and the state where one is asked
# for.
sub leave_and_close {
  my ( $dir, %opt ) = @_;
  $dir->child($_)->spew_utf8('') for '.karr.lock', '.karr.log';
  $dir->child('.karr.state')->spew_raw( $opt{state} ) if defined $opt{state};
  close_dir($dir);
  return;
}

# Two boards with an agent each: `a` is the one whose directory is closed,
# `b` the sound one beside it.
sub scene {
  my ( %opt ) = @_;
  my ( $a, $b ) = ( make_board(), make_board() );
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my %s = ( a => $a, b => $b, dir => $dir,
    runs_a => $dir->child('a.txt'), runs_b => $dir->child('b.txt'),
    lock   => $a->child('.karr.lock'), state => $a->child('.karr.state') );
  $a->child('.karr')->spew_utf8("command: echo run >> '$s{runs_a}'\nmax_runtime: 60\n");
  $b->child('.karr')->spew_utf8("command: echo run >> '$s{runs_b}'\nmax_runtime: 60\n");
  leave_and_close( $a, %opt ) unless $opt{open};
  return \%s;
}

# The same two boards as the two steps of a chain, the closed one first.
sub chain_scene {
  my ( $kind, %opt ) = @_;
  my $s = scene(%opt);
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

# The names in a directory, and what the state file is: its bytes, or undef.
sub names_in { join ' ', sort map { $_->basename } $_[0]->children }
sub bytes_of { $_[0]->exists ? $_[0]->slurp_raw : undef }

# The system's own words for the failure: no path, no call, no sentence of a
# library around them.
my $ERRNO = qr/[^\/():'\n]+/;

# ---------------------------------------------------------------------------
# An ordinary tick
# ---------------------------------------------------------------------------

for my $case ( [ 'with no state yet', undef ], [ 'with a state', $STATE ] ) {
  my ( $name, $state ) = @$case;

  subtest "tick: a board $name that cannot be written is skipped and named" => sub {
    my $s     = scene( state => $state );
    my $names = names_in( $s->{a} );

    my ( $exit, $died, $warned ) = tick($s);
    is $died, '', 'the tick does not die';
    is $exit, 0, 'and ends as it would have';
    is runs_of( $s->{runs_a} ), 0, 'no agent is started on the board';
    my @lines = lines_about( $warned, qr/\Q$s->{state}\E/ );
    is scalar @lines, 1, 'the terminal is told once' or diag $warned;
    like $lines[0] // '',
      qr/\Akarr-foundation: \Q$s->{state}\E cannot be written: $ERRNO -- board skipped\n\z/,
      'with the file and the system reason';
    unlike $warned, qr/error in \Q$s->{a}\E/, 'and not as the error of a run';
    is bytes_of( $s->{state} ), $state, 'the state is as it was';
    is names_in( $s->{a} ), $names, 'and nothing else is left in the directory';
    ok !App::karr::Foundation->new( _config_data => {} )->_lock_held( $s->{a} ),
      'nobody holds the board';
    is runs_of( $s->{runs_b} ), 1, 'the sound board ran';

    ( $exit, $died, $warned ) = tick($s);
    is runs_of( $s->{runs_a} ), 0, 'the next tick starts none either';
    is scalar( lines_about( $warned, qr/\Q$s->{state}\E/ ) ), 1, 'and says it again'
      or diag $warned;

    open_all();
    ( $exit, $died, $warned ) = tick($s);
    is runs_of( $s->{runs_a} ), 1, 'once the directory can be written the board runs';
    unlike $warned, qr/\Q$s->{state}\E/, 'with nothing said about the file';
    like bytes_of( $s->{state} ) // '', qr/"last_run"/, 'and the run is written down';
    like bytes_of( $s->{state} ) // '', qr/"on_drained_hash"\s*:\s*"abc"/,
      'on top of the state that was there'
      if defined $state;
  };
}

# ---------------------------------------------------------------------------
# A ticket step
# ---------------------------------------------------------------------------

subtest 'ticket step: a state that cannot be written leaves the step pending, named' => sub {
  my $s = chain_scene('ticket');
  my ( $exit, $died, $warned, $out ) = chain_tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';

  my $step = chain_store( $s->{hub} )->step(1);
  is $step->{state}, 'pending', 'the step waits';
  like $step->{result}{detail} // '',
    qr/\Aboard skipped: \.karr\.state cannot be written: $ERRNO\z/,
    'for the file by its name and the system reason';
  unlike stored($s), qr/\Q$s->{a}\E\/\.karr/, 'and nothing stored says where it lies here';
  unlike stored($s), qr/spew|temp file|atomic/i, 'nor what the library said of it';
  my @lines = lines_about( $warned, qr/\Q$s->{state}\E/ );
  is scalar @lines, 1, 'the terminal is told once' or diag $warned;
  like $lines[0] // '',
    qr/\Akarr-foundation: \Q$s->{state}\E cannot be written: $ERRNO -- board skipped\n\z/,
    'with the file and the system reason';
  is runs_of( $s->{runs_a} ), 0, 'no agent is started';
  ok !$s->{state}->exists, 'and no state is left behind';

  is runs_of( $s->{runs_b} ), 1, 'the agent of the sound board ran';

  chain_tick($s);
  is runs_of( $s->{runs_a} ), 0, 'the next tick starts none either';
  is chain_store( $s->{hub} )->step(1)->{state}, 'pending', 'and the step still waits';
  open_all();
};

# ---------------------------------------------------------------------------
# The write itself
# ---------------------------------------------------------------------------

subtest 'a state that cannot be written is named, and nothing is changed' => sub {
  for my $case ( [ 'no state yet', undef ], [ 'a state', $STATE ] ) {
    my ( $name, $state ) = @$case;
    my $s = scene( state => $state );
    my $f = App::karr::Foundation->new( _config_data => {} );
    can_ok( $f, '_state_write_problem' ) or do { open_all(); return };
    my $names = names_in( $s->{a} );

    my ( $problem, $died, $warned ) = capture( sub { $f->_state_write_problem( $s->{a} ) } );
    is $died, '', "$name: it does not throw";
    like $problem // '', qr/\A\Q$s->{state}\E cannot be written: $ERRNO\z/,
      "$name: the caller is told the file and the system reason";
    is $warned, '', "$name: and says nothing itself";
    is bytes_of( $s->{state} ), $state, "$name: the state is as it was";
    is names_in( $s->{a} ), $names, "$name: nothing is left in the directory";
    open_all();
  }
};

subtest 'a state that can be written is written back as it was' => sub {
  my @cases = (
    [ 'no state yet',        undef ],
    [ 'a state',             $STATE ],
    [ 'one that is no JSON', '{"cooldown_level":2,"attempts":{"1"' ],
  );
  for my $case ( @cases ) {
    my ( $name, $state ) = @$case;
    my $s = scene( open => 1 );
    my $f = App::karr::Foundation->new( _config_data => {} );
    can_ok( $f, '_state_write_problem' ) or return;
    $s->{state}->spew_raw($state) if defined $state;
    my $names = names_in( $s->{a} );
    my $inode = defined $state ? ( stat "$s->{state}" )[1] : undef;

    my ( $problem, $died, $warned ) = capture( sub { $f->_state_write_problem( $s->{a} ) } );
    is $died, '', "$name: it does not throw";
    is $problem, undef, "$name: there is no problem";
    is $warned, '', "$name: and nothing is said";
    is bytes_of( $s->{state} ), $state, "$name: the state is as it was";
    is names_in( $s->{a} ), $names, "$name: nothing is left in the directory";
    # Found out by writing, not from the mode of the directory: the file was
    # replaced by one that holds the same.
    isnt( ( stat "$s->{state}" )[1], $inode, "$name: and it was written" )
      if defined $state;
  }
};

subtest 'under --dry-run nothing is written, so nothing is asked' => sub {
  my $s = scene( state => $STATE );
  my $f = App::karr::Foundation->new( _config_data => {}, dry_run => 1 );
  can_ok( $f, '_state_write_problem' ) or do { open_all(); return };
  my ( $problem, $died, $warned ) = capture( sub { $f->_state_write_problem( $s->{a} ) } );
  is $problem, undef, 'there is no problem';
  is $warned, '', 'and nothing is said';
  is bytes_of( $s->{state} ), $STATE, 'the state is as it was';
  open_all();
};

# ---------------------------------------------------------------------------
# What keeps nothing in .karr.state is not held back
# ---------------------------------------------------------------------------

# A shell step runs a command under the board's lock and writes its outcome
# into the chain, which is in the hub. It reads and writes no .karr.state, so
# one that cannot be written loses it nothing.
subtest 'shell step: runs, it keeps nothing in .karr.state' => sub {
  my $s = chain_scene('shell');
  my ( $exit, $died, $warned, $out ) = chain_tick($s);
  is $died, '', 'the tick does not die';
  is $exit, 0, 'and ends as it would have';

  my $step = chain_store( $s->{hub} )->step(1);
  is runs_of( $s->{runs_a} ), 1, 'the command ran';
  is $step->{state}, 'done', 'and the step is what the command made of it';
  is $step->{result}{detail}, 'exit=0', 'with the detail of a command that ran';
  unlike $warned, qr/\Q$s->{state}\E/, 'nothing is said about the state';
  ok !$s->{state}->exists, 'and none is written';

  chain_tick($s);
  is runs_of( $s->{runs_a} ), 1, 'a step that is done is not run again';
  open_all();
};

# The coordination agent runs under the hub's lock and writes the hub's log;
# a failure of it is kept in agents.state beside the config, not in the hub.
subtest 'coordination agent: is called, it keeps nothing in the hub .karr.state' => sub {
  my $hub = make_board();
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $runs = $dir->child('planner.txt');
  my $cfg  = $dir->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( { hub => "$hub", agents => { planner => {
    command => "echo run >> '$runs'", role => 'coordinator' } } } ) );
  leave_and_close($hub);
  my $f = App::karr::Foundation->new( config => "$cfg" );

  my $c = $f->_coordinator;
  $c->want( step => 1, reason => 'a step went stale' )
    or die 'the coordination agent is not wanted';
  my ( $ran, $died, $warned, $out ) = capture( sub { $c->dispatch } );
  is $died, '', 'the call does not die';
  ok $ran, 'the agent is called';
  is runs_of($runs), 1, 'and ran';
  unlike $warned, qr/\.karr\.state/, 'nothing is said about the state';
  ok !$hub->child('.karr.state')->exists, 'and none is written';
  open_all();
};

done_testing;
