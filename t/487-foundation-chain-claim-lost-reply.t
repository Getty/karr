#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
use TestGit qw( require_git_c git_at_least );
use TestSandbox;
require_git_c();

use Config;
use IO::Socket::INET ();
use POSIX ();
use Path::Tiny qw( path tempdir );
use Time::HiRes ();
use TestClosures qw( closures_kill_perl );

use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;
use App::karr::Encoding qw( yaml_load );

# Ticket k487: the claim of a chain step is pushed before the step runs, and a
# claim push that landed on the hub and lost its reply read as "claim not won".
# Nothing ran, and the hub kept the step running under a run that had walked
# away from it. After a push that failed without an answer the executor asks
# again, with the push itself: a hub that holds the step as this run sent it
# says so, and that is a claim like any other. A hub that holds another run's
# claim by then calls this one stale, and it stays lost.
#
# The remote is the one t/416 and t/517 use: `git daemon` on a loopback port
# and a hook on the origin that kills receive-pack -- once the step is
# committed (the reply is lost), or before anything is written (the push never
# arrived). Throwaway repositories only.

my $STEP = 'refs/karr-foundation/chain/step/demo';

my @DAEMONS;
END {
  local $?;
  for my $pid (@DAEMONS) { kill 'TERM', $pid; waitpid $pid, 0 }
}

# ( port, pid ) of a git daemon serving $work, or nothing.
sub start_daemon {
  my ($work) = @_;
  for ( 1 .. 5 ) {
    my $probe = IO::Socket::INET->new( LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1 )
      or return;
    my $port = $probe->sockport;
    close $probe;

    my $pid = fork;
    return unless defined $pid;
    unless ($pid) {
      open STDOUT, '>',  "$work/daemon.log";
      open STDERR, '>>', "$work/daemon.log";
      { exec( 'git', 'daemon', '--export-all', '--enable=receive-pack', '--reuseaddr',
          '--listen=127.0.0.1', "--port=$port", "--base-path=$work", $work ) }
      POSIX::_exit(1);
    }

    # Until it listens, however long this host takes, or until it has given
    # up: another process had the port by then.
    my $deadline = time + 120;
    while ( time < $deadline && waitpid( $pid, POSIX::WNOHANG() ) == 0 ) {
      if ( IO::Socket::INET->new( PeerAddr => '127.0.0.1', PeerPort => $port ) ) {
        push @DAEMONS, $pid;
        return ( $port, $pid );
      }
      Time::HiRes::sleep(0.1);
    }
    kill 'TERM', $pid;
    waitpid $pid, 0;
  }
  return;
}

sub git_ok {
  my (@args) = @_;
  system( 'git', @args ) == 0 or die 'git ' . join( ' ', @args ) . ' failed';
  return;
}

sub chain_store {
  my ($dir) = @_;
  return App::karr::Foundation::ChainStore->new(
    git => App::karr::Git->new( dir => "$dir" ), auto_prune => 0 );
}

# The step as a repository holds it, or undef.
sub step_in {
  my ($dir) = @_;
  my $data = `git -C '$dir' show '$STEP:data' 2>/dev/null`;
  return length $data ? yaml_load($data) : undef;
}

# A bare origin that holds a chain of one shell step, a hub clone of it, a
# second clone for another machine's run, and the repository the step runs in.
# With `daemon` the hub reaches the origin through a git daemon. The caller
# has made KARR_NO_CLI_FALLBACK local.
sub scene {
  my (%opt) = @_;
  plan skip_all => $TestClosures::NO_CLOSURES if $opt{native} && closures_kill_perl();

  $ENV{KARR_NO_CLI_FALLBACK} = '';
  my $work = tempdir( CLEANUP => 1 );
  my $s    = {
    work   => "$work",
    keep   => $work,
    origin => "$work/origin.git",
    hub    => "$work/hub",
    other  => "$work/other",
    target => "$work/target",
  };
  git_ok( 'init', '-q', '--bare', $s->{origin} );
  for my $name (qw( hub other )) {
    system("git clone -q '$s->{origin}' '$s->{$name}' 2>/dev/null") == 0 or die "git clone $name";
    git_ok( '-C', $s->{$name}, 'config', 'user.email', "$name\@karr.test" );
    git_ok( '-C', $s->{$name}, 'config', 'user.name', $name );
  }
  git_ok( 'init', '-q', $s->{target} );
  git_ok( '-C', $s->{target}, 'config', 'user.email', 'target@karr.test' );
  git_ok( '-C', $s->{target}, 'config', 'user.name', 'target' );

  my $store = chain_store( $s->{hub} );
  $store->write_chain( [ {
    id => 'demo', kind => 'shell', repo => $s->{target}, command => 'echo ran >> runs',
  } ] );
  $store->git->push_foundation or die 'publish the chain';
  App::karr::Git->new( dir => $s->{other} )->pull_foundation or die 'pull the chain';

  if ( $opt{daemon} ) {
    plan skip_all => 'fork is not available on this platform' unless $Config{d_fork};
    plan skip_all => 'the reference-transaction hook needs git 2.28'
      unless git_at_least( 2, 28 );
    my ( $port, $pid ) = start_daemon( $s->{work} );
    plan skip_all => 'no git daemon on a loopback port here' unless $port;
    @$s{qw( port daemon )} = ( $port, $pid );
    git_ok( '-C', $s->{hub}, 'config', 'remote.origin.url',
      "git://127.0.0.1:$port/origin.git" );
  }
  $ENV{KARR_NO_CLI_FALLBACK} = $opt{native} ? 1 : '';
  return $s;
}

# The hook that loses the reply for the first step the origin commits; with
# $gone, the daemon goes first, so that nothing answers the next connection.
# TERM, which `git daemon` hands on to the listener it started (KILL would
# leave that one running), and the reply is only lost once the port is closed,
# so the order is not a race.
sub lose_the_reply_for_the_claim {
  my ( $s, $gone ) = @_;
  my $closed = 'for (1..200) { exit 0 unless IO::Socket::INET->new('
    . 'PeerAddr => "127.0.0.1", PeerPort => $ARGV[0] ); '
    . 'select undef, undef, undef, 0.05 }';
  my $down = $gone
    ? "kill -TERM $s->{daemon}\n"
      . "PERL5OPT= '$^X' -MIO::Socket::INET -e '$closed' $s->{port}\n"
    : '';
  my $hook = path("$s->{origin}/hooks/reference-transaction");
  $hook->spew_raw(<<"HOOK");
#!/bin/sh
[ "\$1" = committed ] || exit 0
grep -q ' $STEP\$' || exit 0
[ -e '$s->{work}/lost' ] && exit 0
echo lost >> '$s->{work}/lost'
${down}kill -KILL "\$PPID"
HOOK
  chmod 0755, "$hook" or die "chmod $hook: $!";
  return;
}

# The hook that ends the first push before the origin has written anything.
sub lose_the_first_push {
  my ($s) = @_;
  my $hook = path("$s->{origin}/hooks/pre-receive");
  $hook->spew_raw(<<"HOOK");
#!/bin/sh
[ -e '$s->{work}/lost' ] && exit 0
echo lost >> '$s->{work}/lost'
kill -KILL "\$PPID"
HOOK
  chmod 0755, "$hook" or die "chmod $hook: $!";
  return;
}

sub pushes_lost {
  my ($s) = @_;
  my $lost = path("$s->{work}/lost");
  return $lost->exists ? scalar $lost->lines : 0;
}

# Another machine's run claims the step and publishes the claim, over a
# transport of its own. Returns its run id.
sub another_run_claims {
  my ($s)   = @_;
  my $store = chain_store( $s->{other} );
  $store->git->pull_foundation or die 'the other run pulls';
  my $run = $store->new_run_id;
  $store->update_step( 'demo', sub {
    my ($step) = @_;
    $step->{state}  = 'running';
    $step->{result} = { run => $run };
    return $step;
  } ) or die 'the other run claims';
  $store->git->push_foundation or die 'the other run publishes its claim';
  return $run;
}

# One chain tick in the hub: ( stdout, exit, stderr ). $after_failed_push runs
# once, after the first push of the hub that fails.
#
# STDOUT is captured on its descriptor, not on a localised handle: the git CLI
# route hands its child the descriptor behind STDOUT's own, and with a handle
# beside descriptor 1 the porcelain of a push goes to the terminal instead of
# to karr, which then reads every push as one that said nothing.
sub tick {
  my ( $s, $after_failed_push ) = @_;
  my ( $exit, @warned );
  my $push = \&App::karr::Git::push_foundation;
  no warnings 'redefine';
  local *App::karr::Git::push_foundation = sub {
    my ($git) = @_;
    my $ok = $push->(@_);
    if ( !$ok && $after_failed_push && '' . $git->dir eq $s->{hub} ) {
      my $code = $after_failed_push;
      undef $after_failed_push;
      $code->();
    }
    return $ok;
  };
  local $SIG{__WARN__} = sub { push @warned, @_ };

  my $file = Path::Tiny->tempfile;
  open my $save, '>&', \*STDOUT or die "dup stdout: $!";
  open STDOUT, '>', "$file"     or die "redirect stdout: $!";
  binmode STDOUT, ':encoding(UTF-8)';
  my $ran = eval {
    $exit = App::karr::Foundation->new( _config_data => { hub => $s->{hub} } )
      ->run('chain');
    1;
  };
  my $error = $@;
  open STDOUT, '>&', $save or die "restore stdout: $!";
  close $save;
  die $error unless $ran;

  my $out    = $file->slurp_utf8;
  my $warned = join '', @warned;
  diag "stdout: $out\nstderr: $warned" if $ENV{KARR_TEST_DIAG};
  return ( $out, $exit, $warned );
}

sub runs {
  my ($s) = @_;
  my $file = path( $s->{target} )->child('runs');
  return $file->exists ? scalar( () = $file->lines ) : 0;
}

sub step_lines {
  my ($out) = @_;
  return grep { /\Astep demo / } split /\n/, $out;
}

my $NOT_KNOWN = do {
  my $rest = ' -- not executing; the hub may or may not hold the step as '
    . 'running under this run';
  qr/\Astep demo \(shell\) in \S+: the claim push failed \([a-z]+\)\Q$rest\E\z/;
};

for my $native ( 0, 1 ) {
  my $route = $native ? 'native' : 'git CLI';

  subtest "$route: a claim whose reply was lost is won, and the step runs" => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = scene( native => $native, daemon => 1 );
    lose_the_reply_for_the_claim($s);

    my ( $out, $exit, $warned ) = tick($s);

    is pushes_lost($s), 1, 'the claim was committed on the origin, and the reply to it lost';
    is $exit, 0, 'the tick exits 0';
    unlike $out, qr/not executing/, 'the claim does not read as lost';
    is runs($s), 1, 'the step ran, once';
    my @lines = step_lines($out);
    is scalar @lines, 1, 'one line about the step' or diag $out;
    like $lines[0] // '', qr/: done -- exit=0\z/, 'which says it is done';
    my $hub = step_in( $s->{origin} ) || {};
    is $hub->{state}, 'done', 'the origin holds the step as done';
    is_deeply chain_store( $s->{hub} )->git->unpublished_refs, {},
      'and this clone knows the hub has all of it';
    unlike $warned, qr/stale push/, 'its own claim was not read as a lost race';
  };

  subtest "$route: a claim push that never arrived is sent again" => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = scene( native => $native, daemon => 1 );
    lose_the_first_push($s);

    my ( $out, $exit ) = tick($s);

    is pushes_lost($s), 1, 'the first push ended before the origin wrote anything';
    is $exit, 0, 'the tick exits 0';
    unlike $out, qr/not executing/, 'the claim does not read as lost';
    is runs($s), 1, 'the step ran, once';
    is +( step_in( $s->{origin} ) || {} )->{state}, 'done', 'the origin holds the step as done';
  };

  subtest "$route: a claim another run holds by then is not won" => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = scene( native => $native, daemon => 1 );
    lose_the_first_push($s);

    my $winner;
    my ( $out, $exit ) = tick( $s, sub { $winner = another_run_claims($s) } );

    is pushes_lost($s), 1, 'the first push ended before the origin wrote anything';
    ok defined $winner, 'and another run published its claim after it';
    is $exit, 0, 'the tick exits 0';
    is runs($s), 0, 'the step did not run here';
    my @lines = step_lines($out);
    is scalar @lines, 1, 'one line about the step' or diag $out;
    like $lines[0] // '', qr/: claim not won -- not executing\z/, 'which says the claim is lost';
    my $hub = step_in( $s->{origin} ) || {};
    is $hub->{state}, 'running', 'the origin holds the step as running';
    is +( $hub->{result} || {} )->{run}, $winner, "under the other run's id";
    is +( ( step_in( $s->{hub} ) || {} )->{result} || {} )->{run}, $winner,
      'and this clone holds it the same way';
  };

  subtest "$route: a claim whose reply was lost, on a hub that is gone after it" => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = scene( native => $native, daemon => 1 );
    lose_the_reply_for_the_claim( $s, 'gone' );

    my ( $out, $exit ) = tick($s);

    is pushes_lost($s), 1, 'the claim was committed on the origin, and the reply to it lost';
    is $exit, 0, 'the tick exits 0';
    is runs($s), 0, 'the step did not run: nothing says the claim is there';
    my @lines = step_lines($out);
    is scalar @lines, 1, 'one line about the step' or diag $out;
    like $lines[0] // '', $NOT_KNOWN,
      'which says the push failed and that the hub could not be asked';
    unlike $out, qr/claim not won/, 'not that the claim is lost';
    note 'the origin holds the step as: ' . ( ( step_in( $s->{origin} ) || {} )->{state} // '?' );
  };
}

# Hub review of k417: a claim push that meets the ref lock of the winner of a
# real race, before the winner has committed, is a failed push of class
# 'other', not a stale one. That is the git CLI's reading; no daemon is needed
# for it.
#
# The hub answered that push all the same: it refused every ref of it, so the
# claim is known not to be there (App::karr::Git/push_failure, answered --
# k529). It is not sent again, and the line is "claim not won", whether the
# winner commits afterwards or the lock is a leftover nobody holds
# (t/422-foundation-answered-push.t counts the pushes).
sub lock_the_step {
  my ($s) = @_;
  my $lock = path("$s->{origin}/$STEP.lock");
  $lock->parent->mkpath;
  $lock->spew_raw('');
  return $lock;
}

subtest "git CLI: the winner's ref lock, and the winner commits after the claim push" => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s    = scene();
  my $lock = lock_the_step($s);

  my $winner;
  my ( $out, $exit ) = tick( $s, sub {
    $lock->remove;
    $winner = another_run_claims($s);
  } );

  ok defined $winner, 'the first claim push failed, and the winner committed after it';
  is $exit, 0, 'the tick exits 0';
  is runs($s), 0, 'the loser did not run the step';
  my @lines = step_lines($out);
  is scalar @lines, 1, 'one line about the step' or diag $out;
  like $lines[0] // '', qr/: claim not won -- not executing\z/, 'which says the claim is lost';
  my $hub = step_in( $s->{origin} ) || {};
  is $hub->{state}, 'running', 'the origin holds the step as running';
  is +( $hub->{result} || {} )->{run}, $winner, "under the winner's run id";
};

subtest "git CLI: a ref lock that stays: the hub refused the claim" => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s    = scene();
  my $lock = lock_the_step($s);

  my $failed = 0;
  my ( $out, $exit ) = tick( $s, sub { $failed = 1 } );
  $lock->remove;

  ok $failed, 'the claim push failed';
  is $exit, 0, 'the tick exits 0';
  is runs($s), 0, 'the loser did not run the step';
  my @lines = step_lines($out);
  is scalar @lines, 1, 'one line about the step' or diag $out;
  like $lines[0] // '', qr/: claim not won -- not executing\z/,
    'which says the claim is not won: the hub refused it';
  unlike $out, qr/may or may not/, 'not that the hub may or may not hold the step';
  my $hub = step_in( $s->{origin} ) || {};
  is $hub->{state} // 'pending', 'pending', 'the origin holds the step as pending';
  is $hub->{result}, undef, 'under no run id';
  is +( step_in( $s->{hub} ) || {} )->{state} // 'pending', 'pending',
    'and the claim is taken back in this clone';
};

done_testing;
