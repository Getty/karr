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
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;
use App::karr::Encoding qw( json_decode json_encode );

# Ticket k442: what ends an outage is a run, not a tick.
#
# After a pass over a board, every outcome but common-error reset the board's
# cooldown level and recorded the board's agent as working again. Three of
# those outcomes can come from a pass that never started the agent command: an
# idle tick (ticket mode with no card to give, --dry-run, max_iterations: 0)
# and a drain that threw. An agent in an outage, probed by such a board, was
# declared working without one run of it, and every board on that agent
# started again against the same dead command.
#
# Each scene here is the probe: the agent is recorded failing and its next
# attempt is due, the board carries the level of a cooldown that has expired
# (a board whose cooldown is still running is skipped before any of this), and
# a runs file says whether the command was started. The two controls at the
# top are what makes the rest able to fail: the same scene with a run in it
# does end the outage.
#
# Throwaway repositories, and an agent that is `echo`. No real agent is started.

my $OUTAGE_STARTED = time - 600;

my @KEEP;   # Path::Tiny tempdirs vanish with their object; hold them

sub make_git_repo {
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  system( 'git', '-C', "$dir", 'init', '-q' ) == 0                          or die 'git init';
  system( 'git', '-C', "$dir", 'config', 'user.email', 'a@b.invalid' ) == 0 or die;
  system( 'git', '-C', "$dir", 'config', 'user.name', 'T' ) == 0            or die;
  return $dir;
}

sub read_json {
  my ( $file ) = @_;
  return {} unless $file->exists;
  my $data = json_decode( $file->slurp_utf8 );
  return ref $data eq 'HASH' ? $data : {};
}

# One board on the named agent `fake`, mid-outage.
#   status  => the status of its one card (todo)
#   karr    => further lines for the .karr file
#   command => what the agent command does after it has noted its run
sub scene {
  my ( %arg ) = @_;
  my $repo  = make_git_repo();
  my $store = App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$repo" ) );
  $store->save_task( App::karr::Task->new(
    id     => $store->allocate_next_id,
    status => $arg{status} // 'todo',
    title  => 'tidy the parser',
  ) );

  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $runs    = $dir->child('runs.txt');
  my $command = "echo run >> '$runs'"
    . ( defined $arg{command} ? '; ' . $arg{command}->($repo) : '' );
  my $cfg = $dir->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( { agents => { fake => { command => $command } } } ) );

  $repo->child('.karr')->spew_utf8(
    "agent: fake\nmax_runtime: 60\n" . ( $arg{karr} // '' ) );

  my $s = { repo => $repo, cfg => $cfg, runs => $runs };
  $s->{agent_before} = {
    state         => 'failing',
    failing_since => $OUTAGE_STARTED,
    next_attempt  => 1,
    last_error    => 'rate limit',
  };
  $cfg->sibling('agents.state')->spew_utf8(
    json_encode( { fake => $s->{agent_before} } ) );
  $repo->child('.karr.state')->spew_utf8(
    json_encode( { cooldown_level => 2, cooldown_until => 1 } ) );
  return $s;
}

sub probe {
  my ( $s, %args ) = @_;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, @_ };
  my $res = App::karr::Foundation->new( config => "$s->{cfg}", %args )
    ->_process_repo( $s->{repo} );
  $s->{warned} = join '', @warned;
  return $res;
}

sub runs_of {
  my ( $s ) = @_;
  return 0 unless $s->{runs}->exists;
  return scalar( () = $s->{runs}->slurp_utf8 =~ /^run$/mg );
}

sub agent_of { return read_json( $_[0]{cfg}->sibling('agents.state') )->{fake} // {} }
sub board_of { return read_json( $_[0]{repo}->child('.karr.state') ) }

sub outage_goes_on {
  my ( $s ) = @_;
  is_deeply agent_of($s), $s->{agent_before},
    'the agent is still failing, since when it broke, and no recovery is recorded';
  my $board = board_of($s);
  is $board->{cooldown_level}, 2, 'the board keeps its cooldown level';
  is $board->{cooldown_until}, 1, 'and the cooldown it had';
}

sub outage_is_over {
  my ( $s ) = @_;
  my $agent = agent_of($s);
  is $agent->{state}, 'ok', 'the agent works again';
  is scalar @{ $agent->{recovered} // [] }, 1, 'and the recovery is recorded';
  is $agent->{recovered}[0]{failing_since}, $OUTAGE_STARTED, 'from when it broke';
  is board_of($s)->{cooldown_level}, 0, 'the board starts again at cooldown level 0';
}

# ---------------------------------------------------------------------------
# Controls: a run that was not a common error ends the outage
# ---------------------------------------------------------------------------

subtest 'control: a run that did nothing, and did not fail, ends the outage' => sub {
  my $s   = scene();
  my $res = probe($s);
  is $res->{outcome}, 'idle', 'the pass ends idle';
  is runs_of($s), 1, 'and the agent ran once';
  outage_is_over($s);
};

subtest 'control: a run that fails keeps the outage going' => sub {
  my $s   = scene( command => sub { 'exit 3' } );
  my $res = probe($s);
  is $res->{outcome}, 'common-error', 'the pass ends in a common error';
  is runs_of($s), 1, 'and the agent ran once';
  my $agent = agent_of($s);
  is $agent->{state}, 'failing', 'the agent is still failing';
  is $agent->{failing_since}, $OUTAGE_STARTED, 'since when it broke';
  is board_of($s)->{cooldown_level}, 3, 'and the board cooldown grew';
};

# ---------------------------------------------------------------------------
# An idle tick that started no agent
# ---------------------------------------------------------------------------

subtest 'ticket mode with no card to give starts no agent and ends no outage' => sub {
  # The board changed -- its one card is done -- so the pass takes it up, and
  # ticket mode finds nothing to hand out.
  my $s   = scene( status => 'done', karr => "mode: ticket\n" );
  my $res = probe($s);
  is $res->{outcome}, 'idle', 'the pass ends idle';
  is runs_of($s), 0, 'and the agent was not started';
  outage_goes_on($s);
};

subtest 'a drain that may not run once starts no agent and ends no outage' => sub {
  my $s   = scene( karr => "max_iterations: 0\n" );
  my $res = probe($s);
  is $res->{outcome}, 'idle', 'the pass ends idle';
  is runs_of($s), 0, 'and the agent was not started';
  outage_goes_on($s);
};

subtest '--dry-run starts no agent and does not say the agent works again' => sub {
  my $s    = scene();
  my $file = Path::Tiny->tempfile;
  # Through a real file: the verbose lines are the subject here.
  open my $save, '>&', \*STDOUT or die "dup stdout: $!";
  open STDOUT, '>', "$file"      or die "redirect stdout: $!";
  my $res = eval { probe( $s, dry_run => 1, verbose => 1 ) };
  my $err = $@;
  open STDOUT, '>&', $save or die "restore stdout: $!";
  close $save;
  die $err if $err;

  is $res->{outcome}, 'idle', 'the pass ends idle';
  is runs_of($s), 0, 'and the agent was not started';
  my $said = $file->slurp_utf8;
  like $said, qr/^exec in /m, 'the dry run got as far as the command it would start';
  unlike $said, qr/works again/, 'and says nothing about an agent that works again';
  outage_goes_on($s);
};

# ---------------------------------------------------------------------------
# A drain that threw
# ---------------------------------------------------------------------------

subtest 'a drain that throws before the agent started ends no outage' => sub {
  my $s   = scene( karr => "mode: ticekt\n" );
  my $res = probe($s);
  is $res->{outcome}, 'error', 'the pass ends in an error';
  like $s->{warned}, qr/drain error in .*Unknown mode 'ticekt'/, 'which it warned about';
  is runs_of($s), 0, 'and the agent was not started';
  outage_goes_on($s);
};

subtest 'a drain that throws after the agent ran ends no outage either' => sub {
  # What the run was is what the drain was about to find out when it threw.
  my $s = scene();
  my $res;
  {
    no warnings 'redefine';
    local *App::karr::Foundation::_note_engagement = sub { die "the board went away\n" };
    $res = probe($s);
  }
  is $res->{outcome}, 'error', 'the pass ends in an error';
  like $s->{warned}, qr/drain error in .*the board went away/, 'which it warned about';
  is runs_of($s), 1, 'the agent ran once';
  outage_goes_on($s);
};

# ---------------------------------------------------------------------------
# A drain that ended skipped
# ---------------------------------------------------------------------------

# The one `skipped` that reaches the bookkeeping at all: the clone became
# read-only for the board during the run (k333), so the run is not judged.
# Every other skip returns before the board lock is taken. The agent did run
# here, and the outage ends as it did before k442 -- the ticket changed nothing
# for this case and left open whether a run nobody judged should count.
subtest 'a drain skipped as read-only had a run in it, and ends the outage as before' => sub {
  my $s = scene( command => sub { "git -C '$_[0]' config karr.readonly on" } );
  my $res = probe($s);
  is $res->{outcome}, 'skipped', 'the pass ends skipped';
  like $res->{reason}, qr/read-only for the board/, 'because the clone is read-only now';
  is runs_of($s), 1, 'the agent ran once';
  outage_is_over($s);
};

done_testing;
