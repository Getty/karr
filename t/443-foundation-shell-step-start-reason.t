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

use Errno ();

# The chdir override has to be in place before App::karr::Foundation::Runner is
# compiled: a CORE::GLOBAL replacement only binds ops compiled after it. It
# refuses one directory, and only in a child of this process -- which is where
# the runner changes into the repository, right before it starts the command.
our $NO_CHDIR;
my $TEST_PID;
BEGIN {
  $TEST_PID = $$;
  *CORE::GLOBAL::chdir = sub {
    if ( defined $NO_CHDIR && $$ != $TEST_PID && @_ && "$_[0]" eq $NO_CHDIR ) {
      $! = Errno::ENOENT();
      return 0;
    }
    return @_ ? CORE::chdir( $_[0] ) : CORE::chdir();
  };
}

use Path::Tiny qw( path tempdir );

use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;

# Ticket k443: a shell step that could not be run says why.
#
# The chain executor runs a shell step through the same runner an agent gets,
# and there are two ways that run ends without the command having started:
#
#   1. The runner throws before it forks -- the board log cannot be opened, no
#      pipe, no process. The executor caught that and kept nothing of it: the
#      step failed with exit -1 and the detail "exit=-1", and the message was
#      on no terminal and in no ref.
#   2. The child cannot start the command (k439) -- the repository is gone, no
#      /bin/sh. The runner says so on STDERR and in the board log and hands
#      back 127 or 126; the step failed with "exit=127", which is also what a
#      command that ran and exited 127 leaves.
#
# The step's result.detail is what the planner reads, on whatever machine it
# runs, so the reason belongs there. The detail is pushed (k516): it says that
# the run could not be set up, or which system call failed to start the
# command, and the terminal of the machine that ran the tick has the text and
# the paths. The shape stays: exit is the number it was, and detail starts
# with "exit=N" as it does for every shell step.
#
# Throwaway repositories, commands that are `echo` and `exit`.

my @KEEP;    # tempdirs vanish with their object

sub make_repo {
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  system( 'git', '-C', "$dir", 'init', '-q' ) == 0 or die 'git init';
  system( 'git', '-C', "$dir", 'config', 'user.email', 'fleet@example.com' ) == 0 or die;
  system( 'git', '-C', "$dir", 'config', 'user.name', 'Fleet' ) == 0 or die;
  return $dir;
}

sub chain_store {
  my ( $hub ) = @_;
  return App::karr::Foundation::ChainStore->new(
    git => App::karr::Git->new( dir => "$hub" ) );
}

# One chain tick: ( what it printed, what it warned, its exit code ). STDOUT
# through a real file, with the layer karr-foundation installs itself.
sub tick {
  my ( $hub ) = @_;
  my $file = Path::Tiny->tempfile;
  my @warned;
  open my $save, '>&', \*STDOUT or die "dup stdout: $!";
  open STDOUT, '>', "$file"     or die "redirect stdout: $!";
  binmode STDOUT, ':encoding(UTF-8)';
  my ( $ret, $err );
  {
    local $SIG{__WARN__} = sub { push @warned, @_ };
    eval {
      $ret = App::karr::Foundation->new( _config_data => { hub => "$hub" } )->run('chain');
      1;
    } or $err = $@;
  }
  open STDOUT, '>&', $save or die "restore stdout: $!";
  close $save;
  die $err if defined $err;
  return ( $file->slurp_utf8, join( '', @warned ), $ret );
}

# The step entry the tick wrote for the outcome, and the planner entry.
sub log_of {
  my ( $hub ) = @_;
  my $store = chain_store($hub);
  return map { $store->run_entries($_) } $store->run_ids;
}

sub one_shell_step {
  my ( $command ) = @_;
  my $repo = make_repo();
  my $hub  = make_repo();
  chain_store($hub)->write_chain( [
    { id => 1, kind => 'shell', repo => "$repo", command => $command },
  ] );
  return ( $repo, $hub );
}

# ---------------------------------------------------------------------------
# Control: a command that ran and failed
# ---------------------------------------------------------------------------

subtest 'control: a command that ran and exited non-zero is exit=N and nothing more' => sub {
  my ( $repo, $hub ) = one_shell_step('exit 3');
  my ( $out, $warned ) = tick($hub);

  my $step = chain_store($hub)->step(1);
  is $step->{state}, 'failed', 'the step failed';
  is $step->{result}{exit}, 3, 'with its exit code';
  is $step->{result}{detail}, 'exit=3', 'and the detail is the exit code alone';
  like $out, qr/^step 1 \(shell\).*: failed -- exit=3$/m, 'which is what the tick prints';
  is $warned, '', 'and nothing is warned';
};

# ---------------------------------------------------------------------------
# The runner throws before the command is started
# ---------------------------------------------------------------------------

subtest 'a run the runner could not set up leaves its reason in the step and on the terminal' => sub {
  my ( $repo, $hub ) = one_shell_step(q{echo ran >> marker});
  # A directory where the board log has to go: the runner cannot write its
  # START line and throws, before anything is forked.
  path($repo)->child('.karr.log')->mkpath;

  my ( $out, $warned, $exit ) = tick($hub);
  is $exit, 0, 'the tick finished';
  ok !path($repo)->child('marker')->exists, 'the command never ran';

  my $step = chain_store($hub)->step(1);
  note "detail: $step->{result}{detail}";
  is $step->{state}, 'failed', 'the step failed, as it did';
  is $step->{result}{exit}, -1, 'with the exit code it had';
  like $step->{result}{detail}, qr/\Aexit=-1: an error on the machine that ran the tick; its output has the text\z/,
    'and the detail says what stood in the way'
    or diag 'detail was: ' . ( $step->{result}{detail} // 'undef' );
  unlike $step->{result}{detail}, qr/ at \S+ line \d+/, 'without a place in karr';
  like $warned, qr/^karr-foundation: error in \Q$repo\E: .*\.karr\.log/m,
    'STDERR has the text';

  my ( $entry ) = grep {
    $_->{event} eq 'step' && ( $_->{state} // '' ) eq 'failed' } log_of($hub);
  is $entry->{detail}, $step->{result}{detail}, 'the run log carries the same detail';
  my ( $planner ) = grep { $_->{event} eq 'planner' } log_of($hub);
  is $planner->{reason}, $step->{result}{detail}, 'and so does what the planner is wanted for';

  like $out, qr/^step 1 \(shell\).*: failed -- exit=-1: .*\.karr\.log/m,
    'the tick prints it' or diag "the tick printed:\n$out";
  ok !path($repo)->child('.karr.lock')->exists, 'and the board lock is released';
};

# ---------------------------------------------------------------------------
# The child cannot start the command (k439)
# ---------------------------------------------------------------------------

subtest 'a command that could not be started leaves its reason in the step' => sub {
  my ( $repo, $hub ) = one_shell_step(q{echo ran >> marker});

  my ( $out, $warned, $exit );
  {
    local $NO_CHDIR = "$repo";
    ( $out, $warned, $exit ) = tick($hub);
  }
  is $exit, 0, 'the tick finished';
  ok !path($repo)->child('marker')->exists, 'the command never ran';

  my $step = chain_store($hub)->step(1);
  note "detail: $step->{result}{detail}";
  is $step->{state}, 'failed', 'the step failed, as it did';
  is $step->{result}{exit}, 127, 'with the exit code of a command that could not be started';
  like $step->{result}{detail},
    qr/\Aexit=127: cannot start the command: chdir the repository: \S/,
    'and the detail says why, which "exit=127" from a command that ran does not'
    or diag 'detail was: ' . ( $step->{result}{detail} // 'undef' );

  my ( $entry ) = grep {
    $_->{event} eq 'step' && ( $_->{state} // '' ) eq 'failed' } log_of($hub);
  is $entry->{detail}, $step->{result}{detail}, 'the run log carries the same detail';

  is scalar( () = $warned =~ /cannot start the command in \Q$repo\E: chdir \Q$repo\E: \S/g ), 1,
    'STDERR says it once, as the runner does for every run (k439)'
    or diag "warned:\n$warned";
  like $out, qr/^step 1 \(shell\).*: failed -- exit=127: cannot start the command: chdir /m,
    'and the tick prints the detail' or diag "the tick printed:\n$out";
  like path($repo)->child('.karr.log')->slurp_utf8, qr/START-FAILED chdir \Q$repo\E: \S/,
    'the board log has it too';
};

done_testing;
