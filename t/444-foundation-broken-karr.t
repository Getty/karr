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

# Ticket k444: a board whose .karr cannot be taken at its word runs no agent.
# It is skipped for the tick with the reason, on the terminal and in --status,
# instead of running under the fleet defaults or under a coerced number.
#
# Throwaway repositories, and an agent that is `echo`. No real agent is started.

my @KEEP;   # Path::Tiny tempdirs vanish with their object; hold them

sub make_git_repo {
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  system( 'git', '-C', "$dir", 'init', '-q' ) == 0                          or die 'git init';
  system( 'git', '-C', "$dir", 'config', 'user.email', 'a@b.invalid' ) == 0 or die;
  system( 'git', '-C', "$dir", 'config', 'user.name', 'T' ) == 0            or die;
  return $dir;
}

sub make_board {
  my $repo  = make_git_repo();
  my $store = App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$repo" ) );
  $store->save_task( App::karr::Task->new(
    id     => $store->allocate_next_id,
    status => 'todo',
    title  => 'tidy the parser',
  ) );
  return $repo;
}

# One board with the given .karr, in a fleet whose default command is what a
# board without a readable .karr would fall back on.
sub scene {
  my ( $karr, %config ) = @_;
  my $repo = make_board();
  my $dir  = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $runs = $dir->child('runs.txt');
  my $cfg  = $dir->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( {
    dirs            => ["$repo"],
    default_command => "echo run >> '$runs'",
    %config,
  } ) );
  $repo->child('.karr')->spew_utf8($karr) if defined $karr;
  return { repo => $repo, cfg => $cfg, runs => $runs };
}

# ( result, everything warned, everything printed )
sub capture {
  my ( $code ) = @_;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, @_ };
  my $file = Path::Tiny->tempfile;
  open my $save, '>&', \*STDOUT or die "dup stdout: $!";
  open STDOUT, '>', "$file"      or die "redirect stdout: $!";
  my $res = eval { $code->() };
  my $err = $@;
  open STDOUT, '>&', $save or die "restore stdout: $!";
  close $save;
  die $err if $err;
  return ( $res, join( '', @warned ), $file->slurp_utf8 );
}

sub tick {
  my ( $s, %args ) = @_;
  return capture( sub {
    App::karr::Foundation->new( config => "$s->{cfg}", %args )->run;
  } );
}

sub runs_of {
  my ( $s ) = @_;
  return 0 unless $s->{runs}->exists;
  return scalar( () = $s->{runs}->slurp_utf8 =~ /^run$/mg );
}

sub skipped_with {
  my ( $karr, $reason ) = @_;
  my $s    = scene($karr);
  my $file = $s->{repo}->child('.karr');

  my ( undef, $warned ) = tick($s);
  is runs_of($s), 0, 'no agent is started';
  my @lines = grep { /\Q$file\E/ } split /^/, $warned;
  is scalar @lines, 1, 'the terminal is told once' or diag $warned;
  like $lines[0] // '', qr/\Akarr-foundation: \Q$file\E$reason.* -- board skipped\n\z/,
    'with the file and what is wrong with it';
  ok !$s->{repo}->child('.karr.state')->exists, 'and nothing is recorded for the board';

  my ( undef, undef, $status ) = tick( $s, status => 1 );
  like $status, qr/\Q@{[ $s->{repo}->basename ]}\E\n  1 tasks  \[karr-error\]/,
    '--status still lists the board, flagged, and with no agent';
  like $status, qr/^  karr-error:  \Q$file\E$reason/m, '--status names the reason';
  return;
}

# ---------------------------------------------------------------------------
# A file that does not load
# ---------------------------------------------------------------------------

my %BROKEN = (
  'broken YAML'     => [ "mode: ticket\n  claude: [\n", qr/ does not parse: / ],
  'an unclosed quote' => [ qq{command: "echo\n},        qr/ does not parse: / ],
  'a list'          => [ "- mode: ticket\n",          qr/ is not a mapping/ ],
  'a scalar'        => [ "ticket\n",                  qr/ is not a mapping/ ],
  'a number'        => [ "0\n",                       qr/ is not a mapping/ ],
);

for my $name ( sort keys %BROKEN ) {
  subtest "a .karr holding $name" => sub { skipped_with( @{ $BROKEN{$name} } ) };
}

subtest 'a .karr that is not UTF-8' => sub {
  # Latin-1 bytes: read leniently they would become a prompt nobody wrote.
  my $s = scene('');
  $s->{repo}->child('.karr')->spew_raw("prompt: caf\xE9\n");
  my ( undef, $warned ) = tick($s);
  is runs_of($s), 0, 'no agent is started';
  like $warned, qr/^karr-foundation: .*\.karr does not parse: .*UTF-8.* -- board skipped$/m,
    'and the terminal is told why';
};

# ---------------------------------------------------------------------------
# A number that is not one
# ---------------------------------------------------------------------------

my @NUMERIC = qw(
  max_runtime max_attempts max_iterations cooldown_base cooldown_max
  on_drained_max_runtime on_drained_max_rounds claude_max_turns
);

for my $key (@NUMERIC) {
  for my $value ( '30m', 'none', '' ) {
    subtest "$key: '$value'" => sub {
      skipped_with( qq{$key: "$value"\n}, qr/: $key: "$value" is not a number/ );
    };
  }
}

subtest 'a list where a number belongs' => sub {
  skipped_with( "max_runtime: [30]\n", qr/: max_runtime is not a number/ );
};

# ---------------------------------------------------------------------------
# What keeps running
# ---------------------------------------------------------------------------

my %RUNS = (
  'an empty .karr'     => '',
  'a comment only'     => "# nothing yet\n",
  'an empty document'  => "---\n",
  'an unset number'    => "max_runtime:\n",
  'numbers'            => "max_runtime: 60\ncooldown_base: 1.5\n",
  'a quoted number'    => qq{max_runtime: "60"\n},
  # Numbers keep the meaning they have, in range or not.
  'zero'               => "max_runtime: 0\non_drained_max_rounds: 0\n",
  'a negative number'  => "max_runtime: -1\n",
);

for my $name ( sort keys %RUNS ) {
  subtest "the board runs with $name" => sub {
    my $s = scene( $RUNS{$name} );
    my ( undef, $warned ) = tick($s);
    is runs_of($s), 1, 'the agent runs';
    unlike $warned, qr/board skipped/, 'and nothing is refused';
  };
}

# ---------------------------------------------------------------------------
# Who else reads the file
# ---------------------------------------------------------------------------

subtest 'a broken .karr does not stop the other boards' => sub {
  my $s     = scene("- x\n");
  my $other = make_board();
  $other->child('.karr')->spew_utf8('');
  $s->{cfg}->spew_utf8( YAML::XS::Dump( {
    dirs            => [ "$s->{repo}", "$other" ],
    default_command => "echo run >> '$s->{runs}'",
  } ) );
  my ( undef, $warned ) = tick($s);
  is runs_of($s), 1, 'the sound board ran';
  like $warned, qr/board skipped/, 'the broken one was named';
};

subtest 'a fleet with no agent keeps its overview and is told too' => sub {
  my $s = scene( "- x\n", default_command => '' );
  my ( undef, $warned, $out ) = tick($s);
  like $out, qr/^No agent will run on any board/, 'the overview is still shown';
  like $out, qr/^  karr-error:  /m, 'with the reason';
  like $warned, qr/^karr-foundation: .* -- board skipped$/m, 'and on STDERR';
};

subtest 'the skip is what a chain step hears' => sub {
  my $s = scene("max_runtime: 30m\n");
  my $f = App::karr::Foundation->new( config => "$s->{cfg}" );
  my ( $res ) = capture( sub { $f->_process_repo( $s->{repo} ) } );
  is $res->{outcome}, 'skipped', 'an agent step finds the board skipped';
  like $res->{reason}, qr/max_runtime: "30m" is not a number/, 'with the reason';

  require App::karr::Foundation::Executor;
  my $step = App::karr::Foundation::Executor->new( foundation => $f );
  ( $res ) = capture( sub {
    $step->_run_shell_step( { command => "echo run >> '$s->{runs}'" }, $s->{repo} );
  } );
  is $res->{state}, 'pending', 'a shell step waits';
  like $res->{detail}, qr/max_runtime: "30m" is not a number/, 'with the reason';
  is runs_of($s), 0, 'and neither ran anything';
};

subtest 'the coordination agent is not started in a hub with a broken .karr' => sub {
  my $s   = scene( undef );
  my $hub = make_board();
  my $ran = $s->{cfg}->sibling('coordinator.txt');
  $s->{cfg}->spew_utf8( YAML::XS::Dump( {
    hub    => "$hub",
    agents => { boss => { command => "echo run >> '$ran'", role => 'coordinator' } },
  } ) );
  $hub->child('.karr')->spew_utf8("max_runtime: none\n");

  my $f = App::karr::Foundation->new( config => "$s->{cfg}" );
  push @{ $f->_coordinator->wanted }, { reason => 'no assignment' };
  my ( $res, $warned ) = capture( sub { $f->_coordinator->dispatch } );
  is $res, 0, 'no call';
  ok !$ran->exists, 'and no run';
  like $warned, qr/not called: .*max_runtime: "none" is not a number/, 'with the reason';
};

done_testing;
