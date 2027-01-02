#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
use TestGit qw( require_git_c );
use TestDenied qw( new_scene run karr_config closed_port_url );
use Path::Tiny qw( path );
require_git_c();

use App::karr::Foundation;
use App::karr::Git;
use App::karr::BoardStore;

# Ticket k445: an auto-block whose push did not land is reported as one that
# did not, not as done. The block itself stays in the clone, as it always has.
#
# Throwaway repositories, a remote that refuses or cannot be reached, and an
# agent that is `true`: ticket mode hands it the one card, it moves nothing.
#
# Ticket k517: "in this clone only" is what a remote that answered and did not
# take the block makes true. A remote that cannot be reached answers nothing,
# so there the line says that the block may or may not be on the remote; that
# it is not, here, is what the test knows and the foundation cannot
# (t/517-foundation-autoblock-lost-reply.t has the remote that took it).

# name, push_failure class, where the log line says the block is, what the
# terminal is told, how the remote is broken
my @ways = (
  [ 'a remote that refuses the push', 'rejected', 'blocked in this clone only',
    sub { qr/^karr-foundation: the auto-block of task#1 in \Q$_[0]\E was not pushed\.\n.*not on the remote/ms },
    sub {
      my ($s) = @_;
      my $hook = path( $s->{origin} )->child( 'hooks', 'pre-receive' );
      $hook->parent->mkpath;
      $hook->spew_utf8("#!/bin/sh\necho 'no blocks here' >&2\nexit 1\n");
      chmod 0755, "$hook" or die "chmod: $!";
    } ],
  [ 'a remote that cannot be reached', 'unreachable', 'may or may not be on the remote',
    sub { qr/^karr-foundation: the push of the auto-block of task#1 in \Q$_[0]\E failed \(unreachable\)\.\nThe block is in this clone and may or may not be on the remote\.$/m },
    sub {
      my ($s) = @_;
      system( 'git', '-C', "$s->{clone}", 'remote', 'set-url', '--push',
        'origin', closed_port_url() ) == 0 or die 'set-url';
    } ],
);

sub card {
  my ($dir) = @_;
  return App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$dir" ) )->find_task(1);
}

sub tick {
  my ($s) = @_;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, @_ };
  my $res = App::karr::Foundation->new( config => "$s->{work}/foundation.yml" )
    ->_process_repo( path( $s->{clone} ) );
  return ( $res, join '', @warned );
}

sub block_lines {
  my ($s) = @_;
  my $log = path( $s->{clone} )->child('.karr.log');
  return $log->exists ? grep { /AUTOBLOCK/ } $log->lines_utf8( { chomp => 1 } ) : ();
}

sub scene {
  my ($s) = ( new_scene( seed => 1 ) );
  is run( $s, 'move', '1', 'todo' )->{exit}, 0, 'a published todo card';
  path( $s->{work} )->child('foundation.yml')->spew_utf8("dirs:\n  - $s->{clone}\n");
  path( $s->{clone} )->child('.karr')
    ->spew_utf8("command: /bin/true\nmode: ticket\nmax_attempts: 1\n");
  return $s;
}

for my $way (@ways) {
  my ( $name, $class, $where, $told, $break ) = @$way;

  subtest $name => sub {
    my $s = scene();
    $break->($s);

    my ( undef, $warned ) = tick($s);
    my @lines = block_lines($s);
    is scalar @lines, 1, 'one line about the block in the board log'
      or diag explain \@lines;
    like $lines[0] // '',
      qr/ AUTOBLOCK-UNPUSHED task#1: push failed \($class\), $where -- auto-block: no progress after 1 attempts \(foundation\)\z/,
      'which says it was not pushed, and why';
    like $warned, $told->( $s->{clone} ), 'and the terminal is told';

    ok card( $s->{clone} )->has_blocked, 'the card stays blocked in this clone';
    ok !card( $s->{origin} )->has_blocked, 'and is not on the remote';

    # The follow-up is unchanged: the local block takes the card out of the
    # actionable set, so nothing tries it again.
    tick($s);
    is scalar( block_lines($s) ), 1, 'the next tick does not try the block again';
  };

  subtest "$name: the block is not counted as done" => sub {
    my $s = scene();
    $break->($s);
    my $done;
    {
      local $SIG{__WARN__} = sub { };
      $done = App::karr::Foundation->new( config => "$s->{work}/foundation.yml" )
        ->_autoblock_task( path( $s->{clone} ), 1, 'auto: nope' );
    }
    is $done, 0, 'false to the caller';
  };
}

# A push that is not atomic can take this card and refuse another ref: the
# block is on the remote then, whatever the push as a whole says.
subtest 'a push that fails after the block landed is an auto-block' => sub {
  my $s = scene();
  is run( $s, 'create', 'not yet published', '--local-only' )->{exit}, 0,
    'a second card this clone still owes the remote';
  system( 'git', '-C', "$s->{origin}", 'config', 'receive.advertiseAtomic', 'false' ) == 0
    or die 'config';
  my $hook = path( $s->{origin} )->child( 'hooks', 'update' );
  $hook->parent->mkpath;
  $hook->spew_utf8(qq{#!/bin/sh\ncase "\$1" in refs/karr/tasks/2/*) exit 1;; esac\n});
  chmod 0755, "$hook" or die "chmod: $!";

  my $done;
  my @warned;
  {
    local $SIG{__WARN__} = sub { push @warned, @_ };
    $done = App::karr::Foundation->new( config => "$s->{work}/foundation.yml" )
      ->_autoblock_task( path( $s->{clone} ), 1, 'auto: nope' );
  }
  is $done, 1, 'true to the caller';
  ok card( $s->{origin} )->has_blocked, 'the block is on the remote';
  like +( block_lines($s) )[0] // '', qr/ AUTOBLOCK task#1: auto: nope\z/, 'logged as one';
  is_deeply \@warned, [], 'and nothing says otherwise';
};

subtest 'control: a push that lands is an auto-block' => sub {
  my $s = scene();
  my ( undef, $warned ) = tick($s);
  my @lines = block_lines($s);
  like $lines[0] // '', qr/ AUTOBLOCK task#1: auto-block: no progress/, 'logged as one';
  unlike $warned, qr/auto-block/, 'with nothing on the terminal';
  ok card( $s->{origin} )->has_blocked, 'and it is on the remote';
};

done_testing;
