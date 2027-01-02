#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
# A t/lib helper before any App::karr module (k402): the guard and the
# retry-pause override only reach code compiled after them. The scenes run
# ticks over plain directories, which discovery would otherwise walk up from
# into whatever repository encloses the temporary directory.
use TestGit ();
use TestProc qw( proc_running );

# Ticket k484. karr-foundation forks in two places: the runner forks the
# command (App::karr::Foundation::Runner::_run_command), and the concurrent
# runner forks one child per board (App::karr::Foundation::_spawn_repo). Both
# happen under the SIGTERM/SIGINT/SIGHUP handler, and a stop signal that
# arrived right at the fork met the wrong process on either side of it:
#
#   child    The child is a copy of the foundation, handler and bookkeeping
#            included. Until it had replaced or emptied them, a stop signal
#            ran the foundation's shutdown in the copy: the command's child
#            went through the handler on its way to the exec, and a board's
#            child still held the list of its siblings and sent every one of
#            them a SIGTERM.
#   parent   The parent noted the child (_live_agent, _live_children) some
#            statements after fork had returned. A stop signal in between ran
#            a handler that knew no child, so the foundation exited and left
#            the command -- or a whole board's drain -- running under init.
#
# What is pinned: the three signals are held back across the fork. The
# command's child takes them with their default action, so it dies of the
# signal and the parent books the run as it books any command a signal
# killed; a board's child answers for its own board and nobody else's. The
# parent takes a signal only once it has noted the child, and then stops it
# the way it stops any other (t/33, t/186, t/440).
#
# The window is a few statements wide, so nothing here waits for luck: the
# fork override below runs a hook inside fork itself, in the child or in the
# parent, before fork returns to the code that called it. It is keyed by the
# sub that called fork, so no other fork of the process meets a hook.

our %IN_CHILD;     # calling sub => code( $nth_fork_of_that_sub )
our %IN_PARENT;    # calling sub => code( $nth_fork_of_that_sub, $child_pid )
our %FORKS;
BEGIN {
  # Before App::karr::Foundation is compiled: a CORE::GLOBAL replacement only
  # binds ops compiled after it.
  *CORE::GLOBAL::fork = sub {
    my $where = ( caller(1) )[3] // '';
    my $n     = ++$FORKS{$where};
    my $pid   = CORE::fork();
    return $pid unless defined $pid;
    if ( $pid ) { $IN_PARENT{$where}->( $n, $pid ) if $IN_PARENT{$where} }
    else        { $IN_CHILD{$where}->( $n )        if $IN_CHILD{$where} }
    return $pid;
  };
}

use Path::Tiny qw( path tempdir );
use POSIX ();

use App::karr::Foundation;

my $RUN   = 'App::karr::Foundation::Runner::_run_command';
my $SPAWN = 'App::karr::Foundation::_spawn_repo';

# Where the shutdown handler ran: one line "PID SIGNAL" per call, appended by
# whichever process ran it.
our $HANDLER_LOG;
{
  package K484::Foundation;
  use Moo;
  extends 'App::karr::Foundation';
  around _handle_shutdown_signal => sub {
    my ( $orig, $self, @args ) = @_;
    main::append( $main::HANDLER_LOG, "$$ $args[0]\n" ) if defined $main::HANDLER_LOG;
    return $self->$orig(@args);
  };
}

$ENV{HOME} = tempdir( CLEANUP => 1 )->stringify;

my $TERM = POSIX::SIGTERM();

# Nothing here assumes a second is enough for anything: a command gets this
# long to be up, a stopped foundation this long to be gone, and what it left
# behind this long to be gone after it.
my $START = 120;
my $STOP  = 60;
my $GONE  = 30;

# Plain open/print/close: these run inside fork and inside a signal handler.
sub append {
  my ( $file, $text ) = @_;
  open my $fh, '>>', "$file" or return;
  print {$fh} $text;
  close $fh;
  return;
}

sub raw {
  my ( $file ) = @_;
  open my $fh, '<', "$file" or return '';
  local $/;
  my $text = <$fh>;
  close $fh;
  return $text // '';
}

sub pid_in {
  my ( $file ) = @_;
  return raw($file) =~ /([0-9]+)/ ? $1 : undef;
}

# A fleet of plain directories, as in t/186: force takes them into the run.
sub fleet {
  my ( %a ) = @_;
  my $work = tempdir( CLEANUP => 1 );
  my @dirs;
  for my $spec ( @{ $a{boards} } ) {
    my $dir = $work->child( $spec->{name} );
    $dir->mkpath;
    $dir->child('.karr')
      ->spew_utf8( "mode: single\nmax_runtime: 300\ncommand: $spec->{command}\n" );
    push @dirs, $dir;
  }
  my $cfg = $work->child('config.yml');
  $cfg->spew_utf8( ( $a{concurrent} ? "concurrent: $a{concurrent}\n" : '' )
    . "dirs:\n" . join( '', map { "  - $_\n" } @dirs ) );
  return ( $work, $cfg, @dirs );
}

# One tick in this process, which comes back only in the process that started
# it. A forked copy that returns out of the library would run the rest of this
# file as a second test process; it leaves here instead.
sub tick {
  my ( $cfg ) = @_;
  my $f   = K484::Foundation->new( config => "$cfg", force => 1, _stream_to_terminal => 0 );
  my $pid = $$;
  local @SIG{qw( TERM INT HUP )} = @SIG{qw( TERM INT HUP )};    # run() sets and resets them
  local %FORKS;
  my @warned;
  my $exit = do {
    local $SIG{__WARN__} = sub { push @warned, $_[0] };
    eval { $f->run };
  };
  my $err = $@;
  POSIX::_exit(99) if $$ != $pid;
  return ( $f, $exit, $err, \@warned );
}

# One tick in a process of its own, for the scenes in which the foundation is
# the one that is stopped: the handler ends in _exit, and the exit status is
# half of what is asserted. The hook sends the signal from inside fork, in the
# parent, the first time $where forks, and leaves the child's pid in a file.
sub stopped_tick {
  my ( $cfg, $where ) = @_;
  my $out     = path($cfg)->sibling('foundation.out');
  my $pidfile = path($cfg)->sibling('child.pid');

  my $driver = CORE::fork() // die "fork: $!";
  unless ( $driver ) {
    open STDIN,  '<', '/dev/null' or POSIX::_exit(120);
    open STDOUT, '>', "$out"      or POSIX::_exit(120);
    open STDERR, '>&', \*STDOUT   or POSIX::_exit(120);
    %FORKS     = ();
    %IN_PARENT = ( $where => sub {
      my ( $n, $pid ) = @_;
      return unless $n == 1;
      append( $pidfile, "$pid\n" );
      kill 'TERM', $$;
    } );
    eval {
      App::karr::Foundation->new( config => "$cfg", force => 1, _stream_to_terminal => 0 )->run;
    };
    POSIX::_exit(98);    # it came back: the signal did not end it
  }

  my %r   = ( out => $out );
  my $end = time + $START + $STOP;
  while ( 1 ) {
    if ( waitpid( $driver, POSIX::WNOHANG() ) > 0 ) {
      @r{qw( ended status )} = ( 1, $? );
      last;
    }
    last if time >= $end;
    select undef, undef, undef, 0.05;
  }
  unless ( $r{ended} ) {
    kill 'KILL', $driver;
    waitpid $driver, 0;
    $r{status} = $?;
  }
  $r{child} = pid_in($pidfile);
  return \%r;
}

# The pids of @pids still running once $seconds are over, or as soon as none is.
sub gone_within {
  my ( $seconds, @pids ) = @_;
  my $end = time + $seconds;
  my @alive;
  while ( 1 ) {
    @alive = grep { proc_running($_) } @pids;
    last if !@alive || time >= $end;
    select undef, undef, undef, 0.05;
  }
  return @alive;
}

# Whatever a red run left. Every command here is one process (exec sleep).
sub sweep {
  my ( @pids ) = grep { defined } @_;
  kill 'KILL', grep { proc_running($_) } @pids;
  return;
}

# ---------------------------------------------------------------------------
# 1. What the command inherits
# ---------------------------------------------------------------------------

# Written once; says for each of the three signals whether the process was
# started with it blocked and with which disposition. Some shells open the
# mask themselves before they exec (dash does), so where /bin/sh is one of
# them "open" proves little here: a child that kept the signals held through
# its exec is caught by the next subtest, whose command then runs.
my $TOOLS = tempdir( CLEANUP => 1 );
my $PROBE = $TOOLS->child('signal-probe.pl');
$PROBE->spew_utf8(<<'PERL');
use strict;
use warnings;
use POSIX ();
my $mask = POSIX::SigSet->new;
POSIX::sigprocmask( POSIX::SIG_BLOCK(), POSIX::SigSet->new, $mask ) or die "sigprocmask: $!";
my %num = ( TERM => POSIX::SIGTERM(), INT => POSIX::SIGINT(), HUP => POSIX::SIGHUP() );
print join( ' ', map {
  $_ . '=' . ( $mask->ismember( $num{$_} ) ? 'blocked' : 'open' ) . '/' . ( $SIG{$_} // 'DEFAULT' )
} qw( TERM INT HUP ) ), "\n";
PERL
my $PROBE_CMD = qq{PERL5OPT=-MTestNoRepo "$^X" "$PROBE"};

subtest 'the command starts with the three signals open and not handled' => sub {
  my $repo = tempdir( CLEANUP => 1 );
  my $f    = App::karr::Foundation->new( _config_data => {}, _stream_to_terminal => 0 );

  {
    local @SIG{qw( TERM INT HUP )} = @SIG{qw( TERM INT HUP )};
    $f->_install_signal_handlers;
    my ( $code, $out ) = $f->_run_command( $repo, { max_runtime => 300 }, $PROBE_CMD );
    is $code, 0, 'the probe ran';
    is $out, "TERM=open/DEFAULT INT=open/DEFAULT HUP=open/DEFAULT\n",
      'under the stop handlers: none blocked, all three at their default action';
  }

  {
    # No handler of the foundation's here, and one signal the caller ignores:
    # what an exec hands on, and what the command has always been given.
    local @SIG{qw( TERM INT HUP )} = ( 'DEFAULT', 'DEFAULT', 'IGNORE' );
    my ( $code, $out ) = $f->_run_command( $repo, { max_runtime => 300 }, $PROBE_CMD );
    is $code, 0, 'the probe ran';
    is $out, "TERM=open/DEFAULT INT=open/DEFAULT HUP=open/IGNORE\n",
      'a signal the caller ignores stays ignored in the command';
  }
  is waitpid( -1, POSIX::WNOHANG() ), -1, 'no child of this process is left over';
};

# ---------------------------------------------------------------------------
# 2. Child side: the command's child, before its exec
# ---------------------------------------------------------------------------

subtest 'SIGTERM to the command\'s child before its exec ends that child alone' => sub {
  my ( $work, $cfg, $first, $later ) = fleet( boards => [
    { name => 'a', command => q{echo ran >> "$KARR_REPO/ran"} },
    { name => 'b', command => q{echo ran >> "$KARR_REPO/ran"} },
  ] );
  my $childpid = $work->child('child.pid');

  local $HANDLER_LOG = $work->child('handler.log');
  local %IN_CHILD = ( $RUN => sub {
    my ( $n ) = @_;
    return unless $n == 1;
    append( $childpid, "$$\n" );
    kill 'TERM', $$;
  } );
  my ( $f, $exit, $err, $warned ) = tick($cfg);

  ok pid_in($childpid), 'the signal was sent inside fork, in the child of the first board\'s command'
    or diag 'the hook never ran -- this subtest is not exercising the window';
  is raw($HANDLER_LOG), '', 'the foundation\'s stop handler did not run in the child'
    or diag 'it ran in (pid signal): ' . raw($HANDLER_LOG) . "the child was " . raw($childpid);

  is $err, '', 'the tick does not throw';
  is $exit, 0, 'and finishes: the foundation itself was not stopped';
  ok !$first->child('ran')->exists, 'the command of the first board never ran';
  is $f->_state_get( $first, 'last_exit' ), 128 + $TERM,
    'the first board is booked as any run a signal killed: 128 + the signal number';
  like raw( $first->child('.karr.log') ), qr/^.*END elapsed=\d+s exit=@{[ 128 + $TERM ]}$/m,
    'and its log ends the run with that code';
  unlike raw( $first->child('.karr.log') ), qr/START-FAILED/, 'which is not a start failure';
  is_deeply [ $later->child('ran')->exists ? $later->child('ran')->lines_utf8 : () ], ["ran\n"],
    'the later board was run exactly once';
  is scalar( grep { $_->child('.karr.lock')->exists } $first, $later ), 0,
    'both boards are unlocked, by the foundation that locked them';
  is waitpid( -1, POSIX::WNOHANG() ), -1, 'no child of this process is left over'
    or diag "warnings were:\n@$warned";
};

# ---------------------------------------------------------------------------
# 3. Child side: a board's child of the concurrent runner
# ---------------------------------------------------------------------------

subtest 'SIGTERM to a board\'s fresh child does not reach the boards beside it' => sub {
  # The first board's command says it is up and then waits to be released. The
  # second board's child is stopped inside fork, once the first is up, and
  # releases the first only after the signal: a child that dies of the signal
  # right there, or answers it with the inherited handler, never gets to.
  my $agent = $TOOLS->child('waiting-agent.pl');
  $agent->spew_utf8(<<'PERL');
use strict;
use warnings;
my $repo = $ENV{KARR_REPO} or die "no KARR_REPO\n";
open my $up, '>', "$repo/up" or die "up: $!";
close $up;
my $give_up = time + 120;
select undef, undef, undef, 0.05 until -e "$repo/release" || time >= $give_up;
exit 3 unless -e "$repo/release";
open my $done, '>', "$repo/done" or die "done: $!";
close $done;
PERL

  my ( $work, $cfg, $first, $second ) = fleet( concurrent => 2, boards => [
    { name => 'a', command => qq{PERL5OPT=-MTestNoRepo "$^X" "$agent"} },
    { name => 'b', command => q{echo ran >> "$KARR_REPO/ran"} },
  ] );
  my $childpid = $work->child('child.pid');

  local $HANDLER_LOG = $work->child('handler.log');
  local %IN_CHILD = ( $SPAWN => sub {
    my ( $n ) = @_;
    return unless $n == 2;
    my $give_up = time + $START;
    select undef, undef, undef, 0.05 until -e "$first/up" || time >= $give_up;
    POSIX::_exit(97) unless -e "$first/up";
    append( $childpid, "$$\n" );
    kill 'TERM', $$;
    append( $first->child('release'), "go\n" );
  } );
  my ( $f, $exit, $err, $warned ) = tick($cfg);

  my $child = pid_in($childpid);
  ok $child, 'the signal was sent inside fork, in the second board\'s child, with the first board\'s command up'
    or diag 'the hook never got there -- this subtest is not exercising the window';
  is raw($HANDLER_LOG), ( $child // '?' ) . " TERM\n",
    'the stop handler ran once, in the child the signal was sent to'
    or diag 'it ran in (pid signal): ' . raw($HANDLER_LOG);

  is $err, '', 'the tick does not throw';
  is $exit, 0, 'and finishes: the foundation itself was not stopped';
  ok $first->child('done')->exists, 'the first board\'s command ran to its end';
  is $f->_state_get( $first, 'last_exit' ), 0, 'and is booked as the clean run it was';
  ok !$second->child('ran')->exists, 'the second board\'s command never ran';
  ok !$second->child('.karr.state')->exists, 'and the stopped child wrote no state';
  is scalar( grep { $_->child('.karr.lock')->exists } $first, $second ), 0,
    'neither board is left locked';
  is waitpid( -1, POSIX::WNOHANG() ), -1, 'no child of this process is left over'
    or diag "warnings were:\n@$warned";
};

# ---------------------------------------------------------------------------
# 4. Parent side: the runner, before it has noted the command
# ---------------------------------------------------------------------------

subtest 'SIGTERM to the foundation right after it forked the command leaves no command behind' => sub {
  my ( $work, $cfg, $board ) = fleet( boards => [
    { name => 'a', command => q{echo $$ > "$KARR_REPO/agent.pid"; exec sleep 300} },
  ] );
  my $r = stopped_tick( $cfg, $RUN );
  my $said = sub { diag "karr-foundation printed:\n" . raw( $r->{out} ) };

  ok $r->{child}, 'the signal was sent inside fork, in the foundation, with the command\'s child forked'
    or diag 'the hook never ran -- this subtest is not exercising the window';
  ok $r->{ended}, "karr-foundation ended within @{[ $START + $STOP ]} s" or $said->();
  is $r->{status} & 127, 0, 'it exited rather than dying of the signal';
  is $r->{status} >> 8, 128 + $TERM, 'with 128 + the signal number, as a stopped drain does'
    or $said->();

  my @pids  = grep { defined } $r->{child}, pid_in( $board->child('agent.pid') );
  my @alive = gone_within( $GONE, @pids );
  is_deeply \@alive, [], 'no process of the command is left'
    or diag "still alive after $GONE s: @alive";
  ok !$board->child('.karr.lock')->exists, 'the lock file is removed';
  ok !App::karr::Foundation->new( _config_data => {} )->_lock_held($board),
    'and a fresh tick finds the lock free';
  sweep(@pids);
};

# ---------------------------------------------------------------------------
# 5. Parent side: the concurrent runner, before it has noted the board's child
# ---------------------------------------------------------------------------

subtest 'SIGTERM to the foundation right after it forked a board\'s child leaves no drain behind' => sub {
  my ( $work, $cfg, $board ) = fleet( concurrent => 2, boards => [
    { name => 'a', command => q{echo $$ > "$KARR_REPO/agent.pid"; exec sleep 300} },
  ] );
  my $r = stopped_tick( $cfg, $SPAWN );
  my $said = sub { diag "karr-foundation printed:\n" . raw( $r->{out} ) };

  ok $r->{child}, 'the signal was sent inside fork, in the foundation, with the board\'s child forked'
    or diag 'the hook never ran -- this subtest is not exercising the window';
  ok $r->{ended}, "karr-foundation ended within @{[ $START + $STOP ]} s" or $said->();
  is $r->{status} & 127, 0, 'it exited rather than dying of the signal';
  is $r->{status} >> 8, 128 + $TERM, 'with 128 + the signal number, as a stopped drain does'
    or $said->();

  # The board's child may have started its command before the signal reached
  # it; it then stops the command itself, as any stopped drain does.
  my @alive = gone_within( $GONE, grep { defined } $r->{child} );
  is_deeply \@alive, [], 'the board\'s child is gone'
    or diag "still alive after $GONE s: @alive";
  my $agent = pid_in( $board->child('agent.pid') );
  is_deeply [ gone_within( $GONE, grep { defined } $agent ) ], [],
    'and no command of the board is running';
  ok !$board->child('.karr.lock')->exists, 'the board is not left locked';

  # A red run: the board's child is a foundation for its board and stops its
  # command on SIGTERM; the sweep is for whatever does not.
  if ( @alive ) {
    kill 'TERM', @alive;
    gone_within( $GONE, @alive );
    $agent //= pid_in( $board->child('agent.pid') );
  }
  sweep( $r->{child}, $agent );
};

done_testing;
