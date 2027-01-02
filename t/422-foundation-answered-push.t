#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# k328: karr-foundation refuses a drain on MSWin32 -- no fork, process groups or /bin/sh there.
BEGIN { plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32' }
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr qw( run_foundation );
require_git_c();

use File::Temp qw( tempdir );
use IO::Socket::INET ();
use Path::Tiny qw( path );
use TestClosures qw( closures_kill_perl );
use TestDenied qw( new_scene run karr_config closed_port_url );

use App::karr::BoardStore;
use App::karr::CloneState;
use App::karr::Encoding qw( yaml_load );
use App::karr::Foundation;
use App::karr::Foundation::ChainStore;
use App::karr::Foundation::Executor;
use App::karr::Git;

# Follow-up of k422 and k529 in karr-foundation. Three places there decided by
# the class of a failed push whether the remote had answered -- everything but
# denied, rejected and stale counted as a push without an answer:
#
#  - the auto-block (App::karr::Foundation/_autoblock_task): whether the push
#    of the block is sent once more, and whether the board log says "blocked in
#    this clone only" or "may or may not be on the remote";
#  - the claim of a chain step (App::karr::Foundation::Executor/_claim): whether
#    the claim push is sent once more, and whether the line says "claim not
#    won" or "the hub may or may not hold the step as running under this run";
#  - the closing line of a failed hub push (App::karr::Foundation/_push_hub),
#    which told a push that got no answer in time to "retry once the remote
#    can be reached".
#
# The class 'other' also holds the push the remote refused ref by ref over a
# leftover ref lock and the push a pre-push hook of this clone never let out.
# Both are answered: nothing of them is on the remote. What decides now is the
# fact App::karr::Git/push_failure carries (answered), asked through
# App::karr::CloneState, as the board commands do since k529:
#
#  - answered: no second push "because nobody answered", and the sharp line;
#  - without an answer (a push that was killed, a remote that is not reached,
#    the timeout): one more push, and the cautious line, as before;
#  - a push without an answer that is still on record in this clone (k529)
#    keeps the lines cautious, as it does for every board command.
#
# The lines themselves are as they were; what changed is when which one is
# chosen. Throwaway repositories only, and a step command that appends one
# line to a file.

my $ROOT = Cwd::abs_path('.');

# No HOME config of the developer, no credential prompt (the board scenes move
# HOME again, each to its own).
my $HOME = tempdir( CLEANUP => 1 );
$ENV{HOME}                = $HOME;
$ENV{GIT_TERMINAL_PROMPT} = 0;

my $CARD1 = 'refs/karr/tasks/1/data';
my $STEP  = 'refs/karr-foundation/chain/step/demo';

# Not a substring of "may or may not be on the remote".
my $MEASURED = qr/(?<!may or may )not on the remote/;
my $CAUTIOUS = qr/may or may not/;

my $HOOK_SAYS_NO = "echo 'pre-push says no' >&2\nexit 1";

sub git_ok {
  my (@args) = @_;
  system( 'git', @args ) == 0 or die 'git ' . join( ' ', @args ) . ' failed';
  return;
}

sub hook {
  my ( $file, $body ) = @_;
  path($file)->parent->mkpath;
  path($file)->spew_raw("#!/bin/sh\n$body\n");
  chmod 0755, "$file" or die "chmod $file: $!";
  return;
}

# A pre-push hook whose first run has its own git killed -- which nothing tells
# this clone apart from a push killed after it sent its refs (t/529) -- and
# which refuses every push after that.
sub killed_once_then_no {
  my ($once) = @_;
  return "if [ ! -e '$once' ]; then : > '$once'; kill -KILL \"\$PPID\"; sleep 5; fi\n"
    . $HOOK_SAYS_NO;
}

sub lock_ref {
  my ( $repo, $ref ) = @_;
  my $lock = path("$repo/$ref.lock");
  $lock->parent->mkpath;
  $lock->spew_raw('');
  return $lock;
}

# Whether this git fails an --atomic push as a whole over a leftover ref lock
# (t/417, t/529): a ref store that keeps no lock file per ref has no such scene.
my $LOCK_SCENE;
sub lock_fails_the_transaction {
  return $LOCK_SCENE if defined $LOCK_SCENE;
  delete local $ENV{GIT_TRACE};
  my $work = tempdir( CLEANUP => 1 );
  my ( $o, $c ) = ( "$work/o.git", "$work/c" );
  git_ok( 'init', '-q', '--bare', $o );
  git_ok( 'init', '-q', $c );
  my $tree = `git -C '$c' hash-object -w -t tree /dev/null`;
  chomp $tree;
  my ( $old, $new ) = map {
    my $oid = `git -C '$c' -c user.name=p -c user.email=p\@karr.test commit-tree $tree -m $_`;
    chomp $oid;
    $oid;
  } qw( old new );
  my $counter = 'refs/karr/meta/next-id';
  system("git -C '$c' push -q '$o' $old:$counter $old:refs/karr/config 2>/dev/null") == 0
    or die 'probe: the seeding push failed';
  path("$o/$counter.lock")->spew_raw('');
  my $out = `LC_ALL=C git -C '$c' push --porcelain --atomic '$o' +$new:$counter +$new:refs/karr/config 2>/dev/null`;
  return $LOCK_SCENE = 2 == ( () = $out =~ /^!.*\(atomic transaction failed\)$/mg ) ? 1 : 0;
}

# ---------------------------------------------------------------------------
# The auto-block
# ---------------------------------------------------------------------------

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

# A published todo card, through the git CLI. The caller has made
# KARR_NO_CLI_FALLBACK local.
sub board_scene {
  $ENV{KARR_NO_CLI_FALLBACK} = '';
  my $s = new_scene( seed => 1 );
  is run( $s, 'move', '1', 'todo' )->{exit}, 0, 'a published todo card';
  path( $s->{work} )->child('foundation.yml')->spew_utf8("dirs:\n  - $s->{clone}\n");
  return $s;
}

# ( true when the block counts as done, what the terminal was told, how often
# the board was pushed ). A push is one App::karr::Git/push, however many git
# commands it takes: after a refusal of every ref the git CLI route asks the
# remote about its leases with a second one.
sub autoblock {
  my ($s) = @_;
  my ( @warned, $pushes );
  my $push = \&App::karr::Git::push;
  my $done = do {
    no warnings 'redefine';
    local *App::karr::Git::push = sub { $pushes++; return $push->(@_) };
    local $SIG{__WARN__} = sub { push @warned, @_ };
    App::karr::Foundation->new( config => "$s->{work}/foundation.yml" )
      ->_autoblock_task( path( $s->{clone} ), 1, 'auto: nope' );
  };
  my $warned = join '', @warned;
  diag "stderr: $warned" if $ENV{KARR_TEST_DIAG};
  return ( $done, $warned, $pushes // 0 );
}

# The block of an answered push: it is known not to be on the remote.
sub is_blocked_here_only {
  my ( $s, $done, $warned ) = @_;
  is $done, 0, 'false to the caller: the block is not on the remote';
  my @lines = block_lines($s);
  is scalar @lines, 1, 'one line about the block in the board log'
    or diag explain \@lines;
  like $lines[0] // '',
    qr/ AUTOBLOCK-UNPUSHED task#1: push failed \(other\), blocked in this clone only -- auto: nope\z/,
    'which says the block is in this clone only, under the class the failure always had';
  unlike $lines[0] // '', $CAUTIOUS, 'not that it may or may not be on the remote';
  like $warned,
    qr/^karr-foundation: the auto-block of task#1 in \Q$s->{clone}\E was not pushed\.\nSaved in this clone, not on the remote: #1\b/m,
    'the terminal is told it was not pushed, and what is saved here and not on the remote';
  unlike $warned, $CAUTIOUS, 'and nothing there says "may or may not" either';
  my $c = karr_config($s);
  is $c->{'karr.lastpushfailure'}, 'other', "recorded under the class 'other'";
  is $c->{'karr.lastpushanswered'}, 'yes', 'and as a push that was answered';
  ok card( $s->{clone} )->has_blocked, 'the card stays blocked in this clone';
  ok !card( $s->{origin} )->has_blocked, 'and is not blocked on the remote';
  return;
}

# The block of a push nobody answered: nothing says where it is.
sub is_blocked_who_knows_where {
  my ( $s, $done, $warned ) = @_;
  is $done, 0, 'false to the caller: it could not be told';
  my @lines = block_lines($s);
  is scalar @lines, 1, 'one line about the block in the board log'
    or diag explain \@lines;
  like $lines[0] // '',
    qr/ AUTOBLOCK-UNPUSHED task#1: push failed \([a-z]+\), may or may not be on the remote -- auto: nope\z/,
    'which says the block may or may not be on the remote';
  unlike $lines[0] // '', qr/in this clone only/, 'not that it is only here';
  like $warned,
    qr/^karr-foundation: the push of the auto-block of task#1 in \Q$s->{clone}\E failed \([a-z]+\)\.\nThe block is in this clone and may or may not be on the remote\.$/m,
    'and the terminal is told the same';
  unlike $warned, $MEASURED, 'nothing says "not on the remote"';
  unlike $warned, qr/was not pushed/, 'nor that the block was not pushed';
  ok card( $s->{clone} )->has_blocked, 'the card stays blocked in this clone';
  return;
}

subtest 'auto-block, a leftover ref lock on the remote: answered, so not sent again' => sub {
  plan skip_all => 'this git does not fail an --atomic push over a leftover ref lock'
    unless lock_fails_the_transaction();
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s    = board_scene();
  my $lock = lock_ref( $s->{origin}, $CARD1 );

  my ( $done, $warned, $pushes ) = autoblock($s);
  $lock->remove;

  is $pushes, 1, 'one push: the remote refused every ref, there is nothing to ask again';
  is_blocked_here_only( $s, $done, $warned );
};

subtest 'auto-block, a pre-push hook in this clone refuses: nothing was sent, so not sent again' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = board_scene();
  hook( "$s->{clone}/.git/hooks/pre-push", $HOOK_SAYS_NO );

  my ( $done, $warned, $pushes ) = autoblock($s);

  is $pushes, 1, 'one push: it never left this clone, there is nothing to ask the remote';
  is_blocked_here_only( $s, $done, $warned );
};

subtest 'auto-block, a push that was killed and then one the hook refuses: still not known' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = board_scene();
  hook( "$s->{clone}/.git/hooks/pre-push", killed_once_then_no("$s->{work}/once") );

  my ( $done, $warned, $pushes ) = autoblock($s);

  is $pushes, 2, 'two pushes: the first ended without an answer, so it was sent once more';
  is_blocked_who_knows_where( $s, $done, $warned );
  is karr_config($s)->{'karr.lastpushanswered'}, 'no',
    'recorded as a push without an answer: the refusal after it does not account for the first';
};

subtest 'auto-block, a remote that is not reached: sent once more, and not known' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = board_scene();
  git_ok( '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', closed_port_url() );

  my ( $done, $warned, $pushes ) = autoblock($s);

  is $pushes, 2, 'two pushes: nobody answered the first';
  is_blocked_who_knows_where( $s, $done, $warned );
};

# The line speaks of a card of this clone, and so does the line beside it that
# names everything this clone has not seen on the remote
# (App::karr::CloneState/failed_push): while a push without an answer is on
# record, neither says "not on the remote". The push just made was answered,
# though, and is not sent again.
subtest 'auto-block, an earlier push without an answer on record, then a refusal by the hook' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = board_scene();
  git_ok( '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', closed_port_url() );
  is run( $s, 'create', 'probe' )->{exit}, 1, 'an earlier command whose push nobody answered';
  is karr_config($s)->{'karr.lastpushanswered'}, 'no', 'which is on record';
  git_ok( '-C', $s->{clone}, 'config', '--unset', 'remote.origin.pushurl' );
  hook( "$s->{clone}/.git/hooks/pre-push", $HOOK_SAYS_NO );

  my ( $done, $warned, $pushes ) = autoblock($s);

  is $pushes, 1, 'one push: this one was answered';
  is_blocked_who_knows_where( $s, $done, $warned );
  is karr_config($s)->{'karr.lastpushanswered'}, 'no', 'the earlier push stays on record';
};

# ---------------------------------------------------------------------------
# The hub: the claim of a chain step, and the closing line of a failed push
# ---------------------------------------------------------------------------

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

# A bare origin that holds a chain of one shell step, a hub clone of it and
# the repository the step runs in (t/487). The caller has made
# KARR_NO_CLI_FALLBACK local.
sub hub_scene {
  my (%opt) = @_;
  plan skip_all => $TestClosures::NO_CLOSURES if $opt{native} && closures_kill_perl();

  $ENV{KARR_NO_CLI_FALLBACK} = '';
  my $work = tempdir( CLEANUP => 1 );
  my $s    = {
    work   => $work,
    origin => "$work/origin.git",
    hub    => "$work/hub",
    target => "$work/target",
    cfg    => "$work/foundation.yml",
  };
  git_ok( 'init', '-q', '--bare', $s->{origin} );
  system("git clone -q '$s->{origin}' '$s->{hub}' 2>/dev/null") == 0 or die 'git clone hub';
  git_ok( 'init', '-q', $s->{target} );
  for my $name (qw( hub target )) {
    git_ok( '-C', $s->{$name}, 'config', 'user.email', "$name\@karr.test" );
    git_ok( '-C', $s->{$name}, 'config', 'user.name', $name );
  }
  path( $s->{cfg} )->spew_utf8("hub: $s->{hub}\ndirs:\n  - $s->{hub}\n");

  my $store = chain_store( $s->{hub} );
  $store->write_chain( [ {
    id => 'demo', kind => 'shell', repo => $s->{target}, command => 'echo ran >> runs',
  } ] );
  $store->git->push_foundation or die 'publish the chain';
  $ENV{KARR_NO_CLI_FALLBACK} = $opt{native} ? 1 : '';
  return $s;
}

# One karr-foundation command in the hub: { exit, stdout, stderr, claim_pushes }
# -- the last one the number of pushes the executor made to publish a claim.
our $IN_CLAIM = 0;
sub hub_run {
  my ( $s, @argv ) = @_;
  my $claim_pushes = 0;
  my $claim = \&App::karr::Foundation::Executor::_claim;
  my $push  = \&App::karr::Foundation::Executor::_push;
  no warnings 'redefine';
  local *App::karr::Foundation::Executor::_claim = sub {
    local $IN_CLAIM = 1;
    return $claim->(@_);
  };
  local *App::karr::Foundation::Executor::_push = sub {
    $claim_pushes++ if $IN_CLAIM;
    return $push->(@_);
  };
  my $r = run_foundation( $ROOT, '--config', $s->{cfg}, @argv );
  diag "stdout: $r->{stdout}\nstderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
  return { %$r, claim_pushes => $claim_pushes };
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

# The claim of an answered push: the hub does not hold it.
sub is_claim_not_won {
  my ( $s, $r ) = @_;
  is $r->{exit}, 0, 'the tick exits 0';
  is runs($s), 0, 'the step did not run';
  my @lines = step_lines( $r->{stdout} );
  is scalar @lines, 1, 'one line about the step' or diag $r->{stdout};
  like $lines[0] // '', qr/: claim not won -- not executing\z/,
    'which says the claim is not won';
  unlike $r->{stdout}, $CAUTIOUS, 'not that the hub may or may not hold it';
  like $r->{stderr}, qr/^Saved in this clone, not on the remote\b/m,
    'the terminal is told what is saved here and not on the remote';
  unlike $r->{stderr}, $CAUTIOUS, 'and nothing there says "may or may not" either';
  my $hub = step_in( $s->{origin} ) || {};
  is $hub->{state} // 'pending', 'pending', 'the origin holds the step as pending';
  is $hub->{result}, undef, 'under no run id';
  is +( step_in( $s->{hub} ) || {} )->{state} // 'pending', 'pending',
    'and the claim is taken back in this clone';
  return;
}

# The claim of a push nobody answered.
sub is_claim_who_knows_where {
  my ( $s, $r ) = @_;
  is $r->{exit}, 0, 'the tick exits 0';
  is runs($s), 0, 'the step did not run: nothing says the claim is there';
  my @lines = step_lines( $r->{stdout} );
  is scalar @lines, 1, 'one line about the step' or diag $r->{stdout};
  like $lines[0] // '', $NOT_KNOWN,
    'which says the push failed and that the hub may or may not hold the step';
  unlike $r->{stdout}, qr/claim not won/, 'not that the claim is lost';
  return;
}

subtest 'claim, a leftover ref lock on the hub: answered, so not sent again' => sub {
  plan skip_all => 'this git does not fail an --atomic push over a leftover ref lock'
    unless lock_fails_the_transaction();
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s    = hub_scene();
  my $lock = lock_ref( $s->{origin}, $STEP );

  my $r = hub_run( $s, 'chain' );
  $lock->remove;

  is $r->{claim_pushes}, 1, 'one claim push: the hub refused every ref';
  is_claim_not_won( $s, $r );
};

subtest 'claim, a pre-push hook in the hub clone refuses: nothing was sent, so not sent again' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = hub_scene();
  hook( "$s->{hub}/.git/hooks/pre-push", $HOOK_SAYS_NO );

  my $r = hub_run( $s, 'chain' );

  is $r->{claim_pushes}, 1, 'one claim push: it never left this clone';
  is_claim_not_won( $s, $r );
};

subtest 'claim, a push that was killed and then one the hook refuses: still not known' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = hub_scene();
  hook( "$s->{hub}/.git/hooks/pre-push", killed_once_then_no("$s->{work}/once") );

  my $r = hub_run( $s, 'chain' );

  is $r->{claim_pushes}, 2, 'two claim pushes: the first ended without an answer';
  is_claim_who_knows_where( $s, $r );
  like $r->{stderr}, qr/^Saved in this clone, may or may not be on the remote\b/m,
    'and the terminal is told the same of what is saved here';
};

# Another process in the hub clone pushes every unpublished ref of the
# namespace, this run's claim included (t/390). While a push of this clone
# without an answer is on record, a refusal does not say where the claim is,
# so the hub is asked once more, as after a push of this run that nobody
# answered.
subtest 'claim, an earlier push of this clone without an answer on record, then a refusal by the hook' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s     = hub_scene();
  my $state = App::karr::CloneState->for_git( App::karr::Git->new( dir => $s->{hub} ) );
  $state->note_push_failure( { class => 'unreachable', reason => 'gone', answered => 0 } );
  ok $state->unanswered_recorded, 'a push without an answer is on record in the hub clone';
  hook( "$s->{hub}/.git/hooks/pre-push", $HOOK_SAYS_NO );

  my $r = hub_run( $s, 'chain' );

  is $r->{claim_pushes}, 2, 'two claim pushes: the hub is asked once more';
  is_claim_who_knows_where( $s, $r );
  unlike $r->{stderr}, $MEASURED, 'and nothing on the terminal says "not on the remote"';
};

# A socket nobody ever accepts on (t/170, t/422): the client connects and
# waits for an answer that never comes.
my $silent = IO::Socket::INET->new(
  LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 50, ReuseAddr => 1,
);

my %TIMEOUT_REASON = (
  0 => qr/the push timed out after 1s, the limit KARR_TRANSPORT_TIMEOUT sets/,
  1 => qr/the remote did not answer within 1s, the limit KARR_TRANSPORT_TIMEOUT sets/,
);

for my $native ( 0, 1 ) {
  my $route  = $native ? 'native' : 'git CLI';
  my $reason = $TIMEOUT_REASON{$native};

  subtest "hub push, $route: a push that got no answer in time is called that" => sub {
    plan skip_all => "cannot listen on 127.0.0.1: $!" unless $silent;
    local $ENV{KARR_NO_CLI_FALLBACK};
    local $ENV{KARR_TRANSPORT_TIMEOUT} = 1;
    my $s   = hub_scene( native => $native );
    my $url = 'git://127.0.0.1:' . $silent->sockport . '/origin.git';
    git_ok( '-C', $s->{hub}, 'remote', 'set-url', '--push', 'origin', $url );

    my $r = hub_run( $s, 'ask', 'which one?' );

    # What stays as it was.
    is $r->{exit}, 0, 'exit 0';
    like $r->{stdout}, qr/Asked question #\d+/, 'the question was asked';
    is `git -C '$s->{origin}' for-each-ref refs/karr-foundation/questions`, '',
      'and is in this clone alone (the silent peer took nothing)';

    # What is said.
    like $r->{stderr},
      qr/^karr-foundation: push of refs\/karr-foundation\/ failed: the remote 'origin' \(\Q$url\E\) gave no answer in time \($reason\)\.$/m,
      'the warning names the remote, KARR_TRANSPORT_TIMEOUT and the limit that applied';
    like $r->{stderr}, qr/^The outcome is not known: the push may have landed\.$/m,
      'and says that the outcome is not known';
    like $r->{stderr}, qr/^Saved in this clone, may or may not be on the remote\b/m,
      'the saved-here line claims nothing about the remote';
    like $r->{stderr}, qr/^Run 'karr sync' to find out and to publish what is missing\.$/m,
      'and karr sync is what settles it';
    unlike $r->{stderr}, qr/could not be reached|can be reached/,
      'nothing says the remote was not reached';
    unlike $r->{stderr}, $MEASURED, 'and nothing says "not on the remote"';
  };
}

subtest 'hub push, a remote that is not reached: the advice to wait for it stays' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = hub_scene();
  git_ok( '-C', $s->{hub}, 'remote', 'set-url', '--push', 'origin', closed_port_url() );

  my $r = hub_run( $s, 'ask', 'which one?' );

  is $r->{exit}, 0, 'exit 0';
  like $r->{stderr}, qr/^karr-foundation: push of refs\/karr-foundation\/ failed\.$/m,
    'the warning as it was';
  like $r->{stderr}, qr/^Saved in this clone, may or may not be on the remote\b/m,
    'the saved-here line claims nothing about the remote';
  like $r->{stderr}, qr/^Run 'karr sync' to retry once the remote can be reached\.$/m,
    'and the advice is right for a remote that was not reached';
  unlike $r->{stderr}, qr/KARR_TRANSPORT_TIMEOUT|outcome is not known/, 'it is no timeout';
};

subtest 'hub push, a pre-push hook in the hub clone refuses: not on the remote' => sub {
  local $ENV{KARR_NO_CLI_FALLBACK};
  my $s = hub_scene();
  hook( "$s->{hub}/.git/hooks/pre-push", $HOOK_SAYS_NO );

  my $r = hub_run( $s, 'ask', 'which one?' );

  is $r->{exit}, 0, 'exit 0';
  like $r->{stderr}, qr/^karr-foundation: push of refs\/karr-foundation\/ failed\.$/m,
    'the warning as it was';
  like $r->{stderr}, qr/^Saved in this clone, not on the remote\b/m,
    'nothing was sent: the saved-here line says "not on the remote"';
  like $r->{stderr}, qr/^Run 'karr sync' to retry\.$/m, 'and the plain advice';
  unlike $r->{stderr}, $CAUTIOUS, 'nothing says "may or may not"';
  unlike $r->{stderr}, qr/can be reached|outcome is not known/,
    'nor anything about a remote that was not reached or did not answer';
};

done_testing;
