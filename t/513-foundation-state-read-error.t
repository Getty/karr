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

use Path::Tiny qw( tempdir );
use YAML::XS ();

use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;
use App::karr::Encoding qw( json_decode );

# Ticket k513: a .karr.state that is there and cannot be read is not a damaged
# one. k446 took every failure to read it as "empty", and the next write put a
# fresh object in its place: the cooldown, the attempt counters and the last
# error of a file that was intact were gone, and a board in cooldown ran its
# agent. Now the file is left alone and the board is skipped for the tick, with
# the file and the system's reason, the way a broken .karr is (k444): on
# STDERR, as [karr-error] in --status, and as the reason a chain step waits
# for -- there without where the repository lies (k512).
#
# A file that reads and does not decode stays what k446 made of it
# (t/446-foundation-unreadable-state.t); one case of it is the control here.
#
# Throwaway repositories, and an agent that is `echo`. No real agent is started.

my @KEEP;   # Path::Tiny tempdirs vanish with their object; hold them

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

# What a board that has run before keeps: nothing in it parks the board, so a
# tick that reads it starts the agent.
my $STATE = '{"attempts":{"1":1},"cooldown_level":2,"hash":"abc",'
  . '"last_error":"rate limit","on_drained_hash":"abc"}';

# One board with an agent and that state file, in a fleet of its own.
sub scene {
  my $repo = make_board();
  my $dir  = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $runs = $dir->child('runs.txt');
  my $cfg  = $dir->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( { dirs => ["$repo"] } ) );
  $repo->child('.karr')->spew_utf8("command: echo run >> '$runs'\nmax_runtime: 60\n");
  my $file = $repo->child('.karr.state');
  $file->spew_utf8($STATE);
  return { repo => $repo, cfg => $cfg, runs => $runs, file => $file };
}

# The two ways a file that is there cannot be read. The first needs a user the
# mode bits hold for; the second is one root cannot read either.
my %UNREADABLE = (
  'without read permission' => {
    skip  => $> == 0 ? 'root reads a file whatever its mode says' : undef,
    break => sub { chmod 0000, "$_[0]{file}" or die "chmod: $!" },
    mend  => sub { chmod 0600, "$_[0]{file}" or die "chmod: $!" },
    # Device, inode, mode, size and mtime: the very file, not written since.
    same  => sub { join ' ', ( stat "$_[0]{file}" )[ 0, 1, 2, 7, 9 ] },
  },
  'that is a directory' => {
    break => sub { $_[0]{file}->remove; $_[0]{file}->mkpath },
    mend  => sub { $_[0]{file}->remove_tree; $_[0]{file}->spew_utf8($STATE) },
    # Still a directory, and nothing was put into it.
    same  => sub {
      -d "$_[0]{file}" ? 'a directory holding ' . $_[0]{file}->children : 'no directory';
    },
  },
);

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

# The system's own words for the failure: no path, no call.
my $ERRNO = qr/[^\/()\n]+/;

for my $name ( sort keys %UNREADABLE ) {
  my $way = $UNREADABLE{$name};

  subtest "a .karr.state $name: the board is skipped, the file left alone" => sub {
    plan skip_all => $way->{skip} if defined $way->{skip};
    my $s    = scene();
    my $file = $s->{file};
    $way->{break}->($s);
    my $was = $way->{same}->($s);

    my ( undef, $warned ) = tick($s);
    is runs_of($s), 0, 'no agent is started';
    my @lines = grep { /\Q$file\E/ } split /^/, $warned;
    is scalar @lines, 1, 'the terminal is told once' or diag $warned;
    like $lines[0] // '',
      qr/\Akarr-foundation: \Q$file\E cannot be read: $ERRNO -- board skipped\n\z/,
      'with the file and the system reason';
    unlike $warned, qr/treated as empty/, 'and not that it counts as empty';
    is $way->{same}->($s), $was, 'the file is as it was';

    my ( undef, $status_warned, $status ) = tick( $s, status => 1 );
    like $status, qr/\Q@{[ $s->{repo}->basename ]}\E\n  1 tasks  \[karr-error\]/,
      '--status lists the board, flagged, and with no agent';
    like $status, qr/^  karr-error:  \Q$file\E cannot be read: $ERRNO$/m,
      '--status names the reason';
    unlike $status_warned, qr/\Q$file\E/, 'and says it once, in the overview';
    is $way->{same}->($s), $was, 'the file is as it was after --status too';

    $way->{mend}->($s);
    is $file->slurp_utf8, $STATE, 'once it can be read it holds what it held'
      if $name eq 'without read permission';
    ( undef, $warned ) = tick($s);
    is runs_of($s), 1, 'and the board runs again';
    unlike $warned, qr/\Q$file\E/, 'with nothing said about the file';
    # The run rewrites what is its own; a key it has no word on shows that it
    # wrote into the state that was there.
    my $data = json_decode( $file->slurp_utf8 );
    is $data->{on_drained_hash}, 'abc', 'on top of the state that was kept';
  };

  subtest "a .karr.state $name: what a chain step hears" => sub {
    plan skip_all => $way->{skip} if defined $way->{skip};
    my $s = scene();
    $way->{break}->($s);
    my $was = $way->{same}->($s);

    my $f = App::karr::Foundation->new( config => "$s->{cfg}" );
    my ( $res ) = capture( sub { $f->_process_repo( $s->{repo}, ticket => 1 ) } );
    is $res->{outcome}, 'skipped', 'the board is skipped';
    like $res->{reason}, qr/\A\.karr\.state cannot be read: $ERRNO\z/,
      'with the file by its name and the system reason';

    my $hub   = make_board();
    my $store = App::karr::Foundation::ChainStore->new(
      git => App::karr::Git->new( dir => "$hub" ) );
    $store->write_chain( [ { id => 1, repo => "$s->{repo}", kind => 'ticket', ticket => 1 } ] );
    my ( undef, $warned, $out ) = capture( sub {
      App::karr::Foundation->new( _config_data => { hub => "$hub" } )->run('chain');
    } );
    my $step   = $store->step(1);
    my $stored = YAML::XS::Dump(
      [ $step, map { $store->run_entries($_) } $store->run_ids ] );
    is $step->{state}, 'pending', 'a ticket step waits';
    like $step->{result}{detail},
      qr/\A(?:board skipped: )?\.karr\.state cannot be read: $ERRNO\z/,
      'for the file by its name';
    unlike $stored, qr/\Q$s->{file}\E/, 'and nothing stored says where it lies here';
    like $warned, qr/^karr-foundation: \Q$s->{file}\E cannot be read: $ERRNO -- board skipped$/m,
      'which the terminal is told';
    is runs_of($s), 0, 'no agent is started';
    is $way->{same}->($s), $was, 'the file is as it was';
    $way->{mend}->($s);
  };

  subtest "a .karr.state $name: nothing is written over it" => sub {
    plan skip_all => $way->{skip} if defined $way->{skip};
    my $s    = scene();
    my $file = $s->{file};
    $way->{break}->($s);
    my $was = $way->{same}->($s);

    # Past the check a tick makes: the file became unreadable while it ran.
    my $f = App::karr::Foundation->new( config => "$s->{cfg}" );
    my ( $got, $warned ) = capture( sub {
      $f->_state_set( $s->{repo}, hash => 'def', last_exit => 0 );
      $f->_state_del( $s->{repo}, 'last_error' );
      $f->_bump_attempts( $s->{repo}, 1 );
      $f->_set_cooldown( $s->{repo}, {} );
      $f->_state_get( $s->{repo}, 'hash' );
    } );
    is $got, undef, 'a key of it has no value';
    is $way->{same}->($s), $was, 'the file is as it was';
    my @lines = grep { /\Q$file\E/ } split /^/, $warned;
    is scalar @lines, 1, 'named once for all of them' or diag $warned;
    like $lines[0] // '',
      qr/\Akarr-foundation: cannot read \Q$file\E: $ERRNO -- left as it is\n\z/,
      'with the system reason and what is made of it';
    $way->{mend}->($s);
  };
}

subtest 'a board beside it runs' => sub {
  my $s     = scene();
  my $other = make_board();
  $other->child('.karr')->spew_utf8("command: echo run >> '$s->{runs}'\nmax_runtime: 60\n");
  $s->{cfg}->spew_utf8( YAML::XS::Dump( { dirs => [ "$s->{repo}", "$other" ] } ) );
  $UNREADABLE{'that is a directory'}{break}->($s);

  my ( undef, $warned ) = tick($s);
  is runs_of($s), 1, 'the sound board ran, the other did not';
  like $warned, qr/^karr-foundation: \Q$s->{file}\E cannot be read: $ERRNO -- board skipped$/m,
    'and the one with the state file was named';
};

subtest 'control: a .karr.state that reads and does not decode counts as empty' => sub {
  my $s    = scene();
  my $file = $s->{file};
  $file->spew_utf8('{"cooldown_level":2,"attempts":{"1"');

  my ( undef, $warned ) = tick($s);
  is runs_of($s), 1, 'the agent runs, as on a board with no state';
  my @lines = grep { /\Q$file\E/ } split /^/, $warned;
  is scalar @lines, 1, 'the file is named once' or diag $warned;
  like $lines[0] // '',
    qr/\Akarr-foundation: cannot read \Q$file\E: does not decode as JSON \(character offset \d+\) -- treated as empty\n\z/,
    'as one that does not decode';
  my $data = eval { json_decode( $file->slurp_utf8 ) };
  ok ref $data eq 'HASH' && defined $data->{last_run},
    'and the next write puts an object in its place';
};

done_testing;
