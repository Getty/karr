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

use App::karr::Foundation;
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;
use App::karr::Encoding qw( json_decode );

# Ticket k446: a .karr.state that cannot be read is said so, once, and counts
# as empty -- whether it does not decode at all or decodes to something that
# is not an object.
#
# Ticket k512: the line names the file and a fixed reason, nothing out of it.
#
# Ticket k513: that is for a file that was read. One that is there and cannot
# be read is not empty and is left as it is; the board is skipped for it
# (t/513-foundation-state-read-error.t).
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

# One board with one todo card and the given text as its .karr.state.
sub scene {
  my ( $content ) = @_;
  my $repo  = make_git_repo();
  my $store = App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$repo" ) );
  $store->save_task( App::karr::Task->new(
    id     => $store->allocate_next_id,
    status => 'todo',
    title  => 'tidy the parser',
  ) );

  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $runs = $dir->child('runs.txt');
  my $cfg  = $dir->child('config.yml');
  $cfg->spew_utf8("--- {}\n");
  $repo->child('.karr')->spew_utf8(
    "command: echo run >> '$runs'\nmax_runtime: 60\n");
  $repo->child('.karr.state')->spew_utf8($content);

  return { repo => $repo, cfg => $cfg, runs => $runs };
}

sub foundation_for {
  my ( $s, %args ) = @_;
  return App::karr::Foundation->new( config => "$s->{cfg}", %args );
}

# Runs $code and answers ( what it warned, what it died of ).
sub warnings_of {
  my ( $code ) = @_;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, @_ };
  eval { $code->(); 1 } or return ( \@warned, $@ );
  return ( \@warned, '' );
}

sub named_lines {
  my ( $s, $warned ) = @_;
  my $file = $s->{repo}->child('.karr.state');
  return grep { /\Q$file\E/ } @$warned;
}

sub runs_of {
  my ( $s ) = @_;
  return 0 unless $s->{runs}->exists;
  return scalar( () = $s->{runs}->slurp_utf8 =~ /^run$/mg );
}

my %UNREADABLE = (
  'garbage'              => "not json at all\n",
  'cut short'            => '{"cooldown_level":2,"attempts":{"1"',
  'an empty file'        => '',
  'two lines of garbage' => "<<<<<<< HEAD\n{}\n",
  'an array'             => '[]',
  'a filled array'       => '[1,2]',
  'a string'             => '"x"',
  'a number'             => '3',
  'null'                 => 'null',
);

for my $name ( sort keys %UNREADABLE ) {
  subtest "a .karr.state holding $name" => sub {
    my $s = scene( $UNREADABLE{$name} );
    my $f = foundation_for($s);

    my ( $warned, $died ) = warnings_of( sub { $f->_process_repo( $s->{repo} ) } );

    is $died, '', 'the tick does not die';
    is runs_of($s), 1, 'and the agent runs, as on a board with no state';
    my @named = named_lines( $s, $warned );
    is scalar @named, 1, 'the file is named once'
      or diag explain $warned;
    like $named[0] // '',
      qr/\Akarr-foundation: cannot read [^\n]+ -- treated as empty\n\z/,
      'in one line, saying what is made of it';

    my $data = eval { json_decode( $s->{repo}->child('.karr.state')->slurp_utf8 ) };
    is ref $data, 'HASH', 'the next write puts an object in its place';
    ok defined $data && ref $data eq 'HASH' && defined $data->{last_run},
      'holding what this tick had to say';
  };
}

# ---------------------------------------------------------------------------
# Nothing out of the file is said, anywhere (k512)
# ---------------------------------------------------------------------------

my $MARKER = 'sekret9931';

my $OFFSET = qr/does not decode as JSON \(character offset \d+\)/;
my %SECRET = (
  'no JSON at all'        => [ "$MARKER\n",                    $OFFSET ],
  'a missing comma'       => [ qq({"a":"x" "$MARKER":1}),      $OFFSET ],
  'a bad literal'         => [ qq({"a":true$MARKER}),          $OFFSET ],
  'garbage behind'        => [ qq({"a":1}$MARKER),             $OFFSET ],
  'bytes that are no UTF-8' => [ qq({"a":"\x{e9}$MARKER"}),    qr/does not decode as JSON/ ],
  'a string'              => [ qq("$MARKER"),                  qr/not a JSON object/ ],
);

for my $name ( sort keys %SECRET ) {
  subtest "nothing of the file is said for $name" => sub {
    my ( $content, $reason ) = @{ $SECRET{$name} };
    my $s    = scene('{}');
    my $file = $s->{repo}->child('.karr.state');
    # Written as bytes: one case is not UTF-8.
    $file->spew_raw($content);

    # --status first: the tick below replaces the file.
    my $out = Path::Tiny->tempfile;
    open my $save, '>&', \*STDOUT or die "dup stdout: $!";
    open STDOUT, '>', "$out"      or die "redirect stdout: $!";
    my ( $status_warned, $status_died ) = warnings_of( sub {
      foundation_for( $s, status => 1 )->run;
    } );
    open STDOUT, '>&', $save or die "restore stdout: $!";
    close $save;
    is $status_died, '', '--status does not die';
    unlike join( '', @$status_warned, $out->slurp_utf8 ), qr/$MARKER|\\x\{?[Ee]9/,
      '--status says nothing of it';

    my ( $warned, $died ) = warnings_of( sub {
      foundation_for($s)->_process_repo( $s->{repo} );
    } );
    is $died, '', 'the tick does not die';
    unlike join( '', @$warned ), qr/$MARKER|\\x\{?[Ee]9/, 'and says nothing of it';
    my @named = named_lines( $s, $warned );
    is scalar @named, 1, 'the file is named once' or diag explain $warned;
    like $named[0] // '',
      qr/\Akarr-foundation: cannot read \Q$file\E: $reason -- treated as empty\n\z/,
      'with a fixed reason';
    my $log = $s->{repo}->child('.karr.log');
    unlike $log->exists ? $log->slurp_utf8 : '', qr/$MARKER/, 'nor is it in the board log';
  };
}

subtest 'a state file that cannot be read at all gives the system reason only' => sub {
  my $s    = scene('{}');
  my $file = $s->{repo}->child('.karr.state');
  $file->remove;
  $file->mkpath;

  my $f = foundation_for( $s, dry_run => 1 );
  my ( $warned, $died ) = warnings_of( sub { $f->_state_get( $s->{repo}, 'hash' ) } );
  is $died, '', 'nothing dies';
  my @named = named_lines( $s, $warned );
  # Not "treated as empty" (k513): nothing was read that could be empty.
  like $named[0] // '',
    qr/\Akarr-foundation: cannot read \Q$file\E: [^\/()\n]+ -- left as it is\n\z/,
    'the reason is the $! text, with no call and no second path';
};

subtest 'a file that stays unreadable is named once per process' => sub {
  # --dry-run writes nothing, so every read of both passes meets the same file.
  my $s = scene('[]');
  my $f = foundation_for( $s, dry_run => 1 );

  my ( $warned, $died ) = warnings_of( sub {
    $f->_process_repo( $s->{repo} ) for 1, 2;
    $f->_state_get( $s->{repo}, 'hash' );
  } );

  is $died, '', 'nothing dies';
  is scalar( named_lines( $s, $warned ) ), 1, 'one line for all the reads'
    or diag explain $warned;
  is $s->{repo}->child('.karr.state')->slurp_utf8, '[]', 'and the file is untouched';
};

subtest 'each unreadable file is named for itself' => sub {
  my $one = scene('[]');
  my $two = scene('{');
  my $f   = foundation_for($one);

  my ( $warned, $died ) = warnings_of( sub {
    $f->_state_get( $_->{repo}, 'hash' ) for $one, $two;
  } );

  is $died, '', 'nothing dies';
  is scalar( named_lines( $one, $warned ) ), 1, 'the first board';
  is scalar( named_lines( $two, $warned ) ), 1, 'and the second';
};

subtest 'the writer and the remover take it as empty too' => sub {
  my $s    = scene('[1]');
  my $f    = foundation_for($s);
  my $file = $s->{repo}->child('.karr.state');

  my ( $warned, $died ) = warnings_of( sub {
    $f->_state_del( $s->{repo}, 'last_error' );
  } );
  is $died, '', 'removing a key does not die';
  is $file->slurp_utf8, '[1]', 'and has nothing to write';

  ( $warned, $died ) = warnings_of( sub {
    $f->_state_set( $s->{repo}, hash => 'abc' );
  } );
  is $died, '', 'setting a key does not die';
  is_deeply json_decode( $file->slurp_utf8 ), { hash => 'abc' },
    'and writes a fresh object';
};

subtest 'a readable or absent state file is not spoken of' => sub {
  for my $content ( '{}', '{"cooldown_level":0}', undef ) {
    my $s = scene('{}');
    my $file = $s->{repo}->child('.karr.state');
    defined $content ? $file->spew_utf8($content) : $file->remove;

    my ( $warned, $died ) = warnings_of( sub {
      foundation_for($s)->_process_repo( $s->{repo} );
    } );
    is $died, '', 'the tick runs';
    is scalar( named_lines( $s, $warned ) ), 0, 'and says nothing about the file';
  }
};

done_testing;
