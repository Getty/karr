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

# As in t/443: one directory the runner's child cannot change into.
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
use YAML::XS ();

use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Task;

# Ticket k516: what a chain run writes under refs/karr-foundation/* is pushed.
# A reason there is a fixed wording, with nothing out of a file foundation read
# and nothing out of an error's text; STDERR of the machine that ran the tick
# has the text. And no message repeats the text of a parser.
#
# Throwaway repositories, and an agent that is `echo`. No real agent is started.

my $MARKER = 'sekret9931';

my @KEEP;    # tempdirs vanish with their object

sub make_repo {
  my ( $name ) = @_;
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  $dir = $dir->child($name) if defined $name;
  $dir->mkpath;
  system( 'git', '-C', "$dir", 'init', '-q' ) == 0 or die 'git init';
  system( 'git', '-C', "$dir", 'config', 'user.email', 'fleet@example.com' ) == 0 or die;
  system( 'git', '-C', "$dir", 'config', 'user.name', 'Fleet' ) == 0 or die;
  return $dir;
}

# A board with one todo card, in a directory whose own name is the marker.
sub make_board {
  my $repo  = make_repo("$MARKER-repo");
  my $store = App::karr::BoardStore->new(
    git => App::karr::Git->new( dir => "$repo" ) );
  $store->save_task( App::karr::Task->new(
    id     => $store->allocate_next_id,
    status => 'todo',
    title  => 'tidy the parser',
  ) );
  # What makes a directory a board to foundation, with nothing configured.
  $repo->child('.karr')->spew_utf8('');
  return $repo;
}

sub chain_store {
  my ( $hub ) = @_;
  return App::karr::Foundation::ChainStore->new(
    git => App::karr::Git->new( dir => "$hub" ) );
}

sub capture {
  my ( $code ) = @_;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, @_ };
  my $file = Path::Tiny->tempfile;
  open my $save, '>&', \*STDOUT or die "dup stdout: $!";
  open STDOUT, '>', "$file"     or die "redirect stdout: $!";
  binmode STDOUT, ':encoding(UTF-8)';
  my $res = eval { $code->() };
  my $err = $@;
  open STDOUT, '>&', $save or die "restore stdout: $!";
  close $save;
  die $err if $err;
  return ( $res, join( '', @warned ), $file->slurp_utf8 );
}

# Every blob in the history of every ref under a namespace, as one text.
sub blobs_of {
  my ( $dir, @namespaces ) = @_;
  my $git = sub {
    open my $fh, '-|', 'git', '-C', "$dir", @_ or die "git: $!";
    binmode $fh;
    local $/;
    my $out = <$fh> // '';
    close $fh or die "git @_ failed";
    return $out;
  };
  my @tips = split ' ', $git->( 'for-each-ref', '--format=%(objectname)', @namespaces );
  return '' unless @tips;
  my $text = '';
  for my $line ( split /\n/, $git->( 'rev-list', '--objects', @tips ) ) {
    my ($oid) = split ' ', $line;
    next unless $git->( 'cat-file', '-t', $oid ) eq "blob\n";
    $text .= $git->( 'cat-file', 'blob', $oid ) . "\n";
  }
  return $text;
}

# One chain tick over one step on $repo, and everything it leaves that is
# pushed. The step's own `repo` key is taken out: the planner wrote that one,
# and the run log repeats it.
sub chain_of {
  my ( $repo, $step, %config ) = @_;
  my $hub = make_repo();
  chain_store($hub)->write_chain( [ { id => 1, repo => "$repo", %$step } ] );
  my $dir = tempdir( CLEANUP => 1 );
  push @KEEP, $dir;
  my $cfg = $dir->child('config.yml');
  $cfg->spew_utf8( YAML::XS::Dump( { hub => "$hub", %config } ) );
  my ( undef, $warned, $out ) = capture( sub {
    App::karr::Foundation->new( config => "$cfg" )->run('chain');
  } );
  my $store  = chain_store($hub);
  my $pushed = join '', blobs_of( $hub, 'refs/karr-foundation/' ),
    blobs_of( $hub, 'refs/karr/' ), blobs_of( $repo, 'refs/karr/' );
  $pushed =~ s/("?)repo\1\s*:\s*("?)\Q$repo\E\2(?![\w\/.-])//g;
  return {
    step    => $store->step(1),
    entries => [ map { $store->run_entries($_) } $store->run_ids ],
    pushed  => $pushed,
    out     => $out,
    warned  => $warned,
  };
}

sub publishes_nothing {
  my ( $c ) = @_;
  like $c->{pushed}, qr/state/, 'the pushed blobs were read';
  unlike $c->{pushed}, qr/$MARKER/, 'nothing local is in any of them'
    or diag $c->{pushed};
}

my $UNSAID
  = 'an error on the machine that ran the tick; its output has the text';

my %SHELL = ( kind => 'shell', command => 'echo ran' );
my %TICKET = ( kind => 'ticket', ticket => 1 );

subtest 'a shell step whose board log cannot be written' => sub {
  my $repo = make_board();
  $repo->child('.karr.log')->mkpath;
  my $c = chain_of( $repo, \%SHELL );
  is $c->{step}{state}, 'failed', 'the step failed';
  is $c->{step}{result}{detail}, "exit=-1: $UNSAID", 'a fixed reason';
  publishes_nothing($c);
  like $c->{warned},
    qr/^karr-foundation: error in \Q$repo\E: .*\Q$repo\E\/\.karr\.log/m,
    'STDERR has the text';
};

subtest 'a shell step whose run dies quoting a value' => sub {
  no warnings 'redefine';
  local *App::karr::Foundation::_run_command = sub {
    die "cannot read '$MARKER' as a duration\n";
  };
  my $c = chain_of( make_board(), \%SHELL );
  is $c->{step}{result}{detail}, "exit=-1: $UNSAID";
  publishes_nothing($c);
  like $c->{warned}, qr/cannot read '$MARKER' as a duration/, 'STDERR has it';
};

subtest 'a shell step whose command could not be started' => sub {
  my $repo = make_board();
  my $c;
  {
    local $NO_CHDIR = "$repo";
    $c = chain_of( $repo, \%SHELL );
  }
  like $c->{step}{result}{detail},
    qr/\Aexit=127: cannot start the command: chdir the repository: \S/,
    'the system call and its error, without the path';
  publishes_nothing($c);
  like $c->{warned}, qr/cannot start the command in \Q$repo\E: chdir \Q$repo\E: /,
    'STDERR has the text';
};

subtest 'a ticket step, an agent: nobody defines' => sub {
  my $repo = make_board();
  $repo->child('.karr')->spew_utf8("agent: $MARKER\n");
  my $c = chain_of( $repo, \%TICKET );
  is $c->{step}{state}, 'pending', 'the step waits';
  is $c->{step}{result}{detail}, 'board skipped: .karr: agent is not defined',
    'saying where, not what';
  publishes_nothing($c);
  like $c->{warned},
    qr/^karr-foundation: error in \Q$repo\E: No agent named '$MARKER'/m,
    'STDERR has the name';
};

subtest 'a ticket step, a default_agent nobody defines' => sub {
  my $c = chain_of( make_board(), \%TICKET, default_agent => $MARKER );
  is $c->{step}{result}{detail},
    'board skipped: the config: agent is not defined', 'saying where';
  publishes_nothing($c);
  like $c->{warned}, qr/No agent named '$MARKER'/, 'STDERR has the name';
};

subtest 'a ticket step, a broken agent definition' => sub {
  my $repo = make_board();
  $repo->child('.karr')->spew_utf8("agent: worker\n");
  my $c = chain_of( $repo, \%TICKET,
    agents => { worker => { command => 'echo', kind => $MARKER } } );
  is $c->{step}{result}{detail},
    'board skipped: the config: an agent definition is not valid';
  publishes_nothing($c);
  like $c->{warned}, qr/unknown kind '$MARKER'/, 'STDERR has the value';
};

subtest 'a ticket step, a probe_every that is no duration' => sub {
  my $repo = make_board();
  $repo->child('.karr')->spew_utf8("agent: worker\n");
  my $c = chain_of( $repo, \%TICKET,
    agents => { worker => { command => 'echo', probe_every => $MARKER } } );
  is $c->{step}{result}{detail},
    'board skipped: the config: an agent definition is not valid';
  publishes_nothing($c);
  like $c->{warned}, qr/cannot read '$MARKER' as a duration/,
    'STDERR has the value';
};

subtest 'a ticket step, a mode: nobody knows' => sub {
  # A step names its card, so mode: is not read: a guard, not a red case.
  my $repo = make_board();
  $repo->child('.karr')->spew_utf8("mode: $MARKER\ncommand: echo ran\n");
  publishes_nothing( chain_of( $repo, \%TICKET ) );
};

subtest 'a ticket step, an error_patterns entry of the board' => sub {
  my $repo = make_board();
  $repo->child('.karr')->spew_utf8(
    "command: echo token-$MARKER\nerror_patterns: [token-$MARKER]\n");
  my $c = chain_of( $repo, \%TICKET );
  is $c->{step}{result}{detail},
    'the agent command failed: the output matched an error_patterns entry of .karr';
  publishes_nothing($c);
  like $c->{warned}, qr/the agent command failed: token-$MARKER/,
    'STDERR has the pattern';
};

subtest 'a ticket step that dies with a path and a value in the text' => sub {
  my $repo = make_board();
  $repo->child('.karr')->spew_utf8("command: echo ran\n");
  my $lock = $repo->child('.karr.lock');
  # Raised where a system error of the run would be.
  my $text = "Error unlink on '$lock': '$MARKER' /srv/$MARKER";
  no warnings 'redefine';
  local *App::karr::Foundation::_cooldown_active = sub { die "$text\n" };
  my $c = chain_of( $repo, \%TICKET );
  is $c->{step}{result}{detail}, "board skipped: $UNSAID", 'a fixed reason';
  publishes_nothing($c);
  like $c->{warned}, qr/^karr-foundation: error in \Q$repo\E: \Q$text\E$/m,
    'STDERR has the whole text';
};

subtest 'a shell step on a board with a broken .karr' => sub {
  my $repo = make_board();
  $repo->child('.karr')->spew_utf8("max_runtime: $MARKER\n");
  my $c = chain_of( $repo, \%SHELL );
  is $c->{step}{result}{detail}, '.karr: max_runtime must be a number';
  publishes_nothing($c);
  like $c->{warned}, qr/\Q$repo\E\/\.karr: max_runtime must be a number/,
    'STDERR names the file';
};

subtest 'a ticket that is not on the board' => sub {
  my $c = chain_of( make_board(), { kind => 'ticket', ticket => 99 } );
  is $c->{step}{stale_reason}, 'ticket 99 is not on the board';
  publishes_nothing($c);
};

# ---------------------------------------------------------------------------
# Parser text, on this machine's terminal
# ---------------------------------------------------------------------------

my %PARSER = (
  'an alias name' => "a: *$MARKER\n",
  'a tag'         => "a: !!$MARKER {b: 1}\n",
);

for my $name ( sort keys %PARSER ) {
  my $yaml = $PARSER{$name};

  subtest "the config with $name" => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $cfg = $dir->child('config.yml');
    $cfg->spew_utf8($yaml);
    eval { App::karr::Foundation->new( config => "$cfg" )->_config_data };
    like $@, qr/\ACannot parse config \Q$cfg\E(?: \(line \d+, column \d+\))?\n\z/,
      'file and position';
  };

  subtest "a ref and the assignment with $name" => sub {
    my $hub = make_repo();
    my $git = App::karr::Git->new( dir => "$hub" );
    my $f   = App::karr::Foundation->new( _config_data => { hub => "$hub" } );
    for my $reader ( $f->_chain_store, $f->_questions ) {
      $git->write_ref( 'refs/karr-foundation/test', $yaml );
      my ( $data, $warned ) = capture( sub {
        $reader->_read_yaml( 'refs/karr-foundation/test', 'that ref' );
      } );
      is $data, undef, 'unread';
      like $warned,
        qr/\Akarr-foundation: cannot read that ref: does not parse(?: \(line \d+, column \d+\))?\n\z/,
        ref($reader) . ' gives the position only';
    }

    my $coordinator = $f->_coordinator;
    $coordinator->assignment_file->parent->mkpath;
    $coordinator->assignment_file->spew_utf8($yaml);
    my ( undef, $warned ) = capture( sub { $coordinator->assignment } );
    unlike $warned, qr/$MARKER/, 'nor does the assignment';
    like $warned, qr/does not parse/;
    $coordinator->assignment_file->remove;
  };
}

done_testing;
