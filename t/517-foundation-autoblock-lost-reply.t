#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
use TestGit qw( require_git_c git_at_least );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();

use Config;
use IO::Socket::INET ();
use POSIX ();
use Path::Tiny qw( path );
use Time::HiRes ();
use TestClosures qw( closures_kill_perl );
use TestDenied qw( new_scene run );

use App::karr::Foundation;
use App::karr::Git;
use App::karr::BoardStore;

# Ticket k517: an auto-block whose push landed on the remote and lost its reply
# was reported as "blocked in this clone only" (k445), which it is not. After a
# push that failed without an answer the foundation asks again, with the push
# itself: the remote that holds the card as sent says so, and that is an
# auto-block like any other. Where the remote does not answer the second time
# either, the line says that much and no more.
#
# The remote is the one t/416 uses: `git daemon` on a loopback port and a
# reference-transaction hook on the origin that kills receive-pack once a card
# is committed. The card is on the remote and the connection ends without an
# answer. For the remote that cannot be asked afterwards the hook takes the
# daemon down first. Throwaway repositories only.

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

# The hook that loses the reply for a card; with $gone, the daemon goes first,
# so that nothing answers the next connection. TERM, which `git daemon` hands
# on to the listener it started (KILL would leave that one running), and the
# reply is only lost once the port is closed, so the order is not a race.
sub lose_the_reply_for_a_card {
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
grep -q ' refs/karr/tasks/' || exit 0
echo lost >> '$s->{work}/lost'
${down}kill -KILL "\$PPID"
HOOK
  chmod 0755, "$hook" or die "chmod $hook: $!";
  return;
}

sub replies_lost {
  my ($s) = @_;
  my $lost = path("$s->{work}/lost");
  return $lost->exists ? scalar $lost->lines : 0;
}

sub card {
  my ($dir) = @_;
  return App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$dir" ) )->find_task(1);
}

sub block_lines {
  my ($s) = @_;
  my $log = path( $s->{clone} )->child('.karr.log');
  return $log->exists ? grep { /AUTOBLOCK/ } $log->lines_utf8( { chomp => 1 } ) : ();
}

# A published todo card in a clone whose remote is the daemon. The caller has
# made KARR_NO_CLI_FALLBACK local.
sub daemon_scene {
  my (%opt) = @_;
  plan skip_all => 'fork is not available on this platform' unless $Config{d_fork};
  plan skip_all => $TestClosures::NO_CLOSURES if $opt{native} && closures_kill_perl();
  plan skip_all => 'the reference-transaction hook needs git 2.28'
    unless git_at_least( 2, 28 );

  $ENV{KARR_NO_CLI_FALLBACK} = '';
  my $s = new_scene( seed => 1 );
  is run( $s, 'move', '1', 'todo' )->{exit}, 0, 'a published todo card';
  path( $s->{work} )->child('foundation.yml')->spew_utf8("dirs:\n  - $s->{clone}\n");

  my ( $port, $pid ) = start_daemon( $s->{work} );
  plan skip_all => 'no git daemon on a loopback port here' unless $port;
  @$s{qw( port daemon )} = ( $port, $pid );
  system( 'git', '-C', $s->{clone}, 'config', 'remote.origin.url',
    "git://127.0.0.1:$port/origin.git" ) == 0 or die 'git config remote.origin.url';
  $ENV{KARR_NO_CLI_FALLBACK} = $opt{native} ? 1 : '';
  return $s;
}

sub autoblock {
  my ($s) = @_;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, @_ };
  my $done = App::karr::Foundation->new( config => "$s->{work}/foundation.yml" )
    ->_autoblock_task( path( $s->{clone} ), 1, 'auto: nope' );
  return ( $done, join '', @warned );
}

for my $native ( 0, 1 ) {
  my $route = $native ? 'native' : 'git CLI';

  subtest "$route: a block whose reply was lost is an auto-block" => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = daemon_scene( native => $native );
    lose_the_reply_for_a_card($s);

    my ( $done, $warned ) = autoblock($s);
    diag "stderr: $warned" if $ENV{KARR_TEST_DIAG};

    is replies_lost($s), 1, 'the block was committed on the origin once, and the reply to it lost';
    ok card( $s->{origin} )->has_blocked, 'the block is on the remote';
    is $done, 1, 'true to the caller';
    my @lines = block_lines($s);
    is scalar @lines, 1, 'one line about the block in the board log'
      or diag explain \@lines;
    like $lines[0] // '', qr/ AUTOBLOCK task#1: auto: nope\z/, 'logged as an auto-block';
    is $warned, '', 'and nothing on the terminal says otherwise';
    is_deeply [ App::karr::Git->new( dir => $s->{clone} )->unpublished_refs ], [ {} ],
      'this clone knows the remote has it';
  };

  subtest "$route: a block whose reply was lost, on a remote that is gone after it" => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    my $s = daemon_scene( native => $native );
    lose_the_reply_for_a_card( $s, 'gone' );

    my ( $done, $warned ) = autoblock($s);
    diag "stderr: $warned" if $ENV{KARR_TEST_DIAG};

    is replies_lost($s), 1, 'the block was committed on the origin once, and the reply to it lost';
    ok card( $s->{origin} )->has_blocked, 'the block is on the remote';
    is $done, 0, 'false to the caller: it could not be told';
    my @lines = block_lines($s);
    is scalar @lines, 1, 'one line about the block in the board log'
      or diag explain \@lines;
    like $lines[0] // '',
      qr/ AUTOBLOCK-UNPUSHED task#1: push failed \([a-z]+\), may or may not be on the remote -- auto: nope\z/,
      'which says the push failed and that the remote could not be asked';
    unlike $lines[0] // '', qr/in this clone only/, 'not that the block is only here';
    like $warned,
      qr/\Akarr-foundation: the push of the auto-block of task#1 in \Q$s->{clone}\E failed \([a-z]+\)\.\nThe block is in this clone and may or may not be on the remote\.\n\z/,
      'and the terminal is told the same';
    unlike $warned, qr/not on the remote|was not pushed/, 'and nothing it did not measure';
    ok card( $s->{clone} )->has_blocked, 'the card stays blocked in this clone';
  };
}

done_testing;
