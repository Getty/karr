#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestEnv;
use TestSandbox;
use TestKarr qw( run_karr run_foundation );
use TestClosures qw( require_native_transport );
use Config ();
use File::Temp ();
use Path::Tiny qw( path tempdir );
use Cwd qw( abs_path );
use IPC::Open3 qw( open3 );
use App::karr::Git;
use App::karr::Encoding qw( yaml_load );

my $root = abs_path('.');
my $work = tempdir( CLEANUP => 1 );
$ENV{HOME} = "$work/home";
$ENV{USERPROFILE} = $ENV{HOME} if $^O eq 'MSWin32';
path($ENV{HOME})->mkpath;
$ENV{GIT_CONFIG_NOSYSTEM} = 1;
$ENV{GIT_CONFIG_GLOBAL} = "$work/home/gitconfig";

sub run_cmd {
  my ( @cmd ) = @_;
  my $err = File::Temp->new;
  my $pid = open3( my $in, my $out, '>&'.fileno($err), @cmd );
  close $in;
  my $stdout = do { local $/; <$out> } // '';
  waitpid $pid, 0;
  my $exit = $? >> 8;
  seek $err, 0, 0 or die "seek stderr: $!";
  my $stderr = do { local $/; <$err> } // '';
  return { exit => $exit, out => $stdout, err => $stderr };
}

sub required {
  my ( $label, @cmd ) = @_;
  my $r = run_cmd(@cmd);
  BAIL_OUT( "$label failed: $r->{out} $r->{err}" ) if $r->{exit};
  return $r;
}

sub setup {
  my ( $name ) = @_;
  my $base = $work->child($name);
  $base->mkpath;
  my $remote = $base->child('origin.git');
  required( 'bare init', 'git', 'init', '-q', '--bare', "$remote" );
  for my $clone (qw( a b )) {
    my $dir = $base->child($clone);
    required( 'clone', 'git', 'clone', '-q', "$remote", "$dir" );
    required( 'identity', 'git', '-C', "$dir", 'config', 'user.email', "$clone\@example.test" );
    required( 'identity', 'git', '-C', "$dir", 'config', 'user.name', $clone );
    $base->child("$clone.yml")->spew_utf8("hub: $dir\ndirs:\n  - $dir\n");
  }
  my $target = $base->child('target');
  required( 'target init', 'git', 'init', '-q', "$target" );
  required( 'target identity', 'git', '-C', "$target", 'config', 'user.email', 'target@example.test' );
  required( 'target identity', 'git', '-C', "$target", 'config', 'user.name', 'target' );
  karr_ok( $base->child('a'), 'init', '--name', 'hub' );
  return ( $base, $remote );
}

# In-process (t/lib/TestKarr.pm): these are sequential calls on one clone.
sub karr {
  my ( $dir, @args ) = @_;
  my $r = run_karr( '.', '--dir', "$dir", @args );
  return { exit => $r->{exit}, out => $r->{stdout}, err => $r->{stderr} };
}
sub karr_ok {
  my ( $dir, @args ) = @_;
  my $r = karr( $dir, @args );
  BAIL_OUT( 'karr '.join(' ', @args)." failed: $r->{out} $r->{err}" ) if $r->{exit};
  return $r;
}
# In-process (t/lib/TestKarr.pm), except the run a second process races: that
# one gets its wrapper through PERL5OPT and needs a perl of its own (k402).
sub foundation {
  my ( $base, $clone, @args ) = @_;
  my $r = run_foundation( "$root", '--config', ''.$base->child("$clone.yml"), @args );
  return { exit => $r->{exit}, out => $r->{stdout}, err => $r->{stderr} };
}
sub foundation_process {
  my ( $base, $clone, @args ) = @_;
  return run_cmd( $^X, "-I$root/lib", "$root/bin/karr-foundation", '--config', ''.$base->child("$clone.yml"), @args );
}
sub foundation_ok {
  my ( $base, $clone, @args ) = @_;
  my $r = foundation( $base, $clone, @args );
  BAIL_OUT( 'foundation '.join(' ', @args)." failed: $r->{out} $r->{err}" ) if $r->{exit};
  return $r;
}
sub oid {
  my ( $repo, $ref ) = @_;
  my $r = run_cmd( 'git', '-C', "$repo", 'rev-parse', '--verify', $ref );
  return undef if $r->{exit};
  chomp $r->{out};
  return $r->{out};
}
sub payload {
  my ( $repo, $ref ) = @_;
  my $r = run_cmd( 'git', '-C', "$repo", 'show', "$ref:data" );
  return $r->{exit} ? undef : $r->{out};
}

subtest 'stale push cannot restore an old answer' => sub {
  my ( $base, $remote ) = setup('answer');
  my $a = $base->child('a');
  my $b = $base->child('b');
  my $ref = 'refs/karr-foundation/questions/1/answer';
  foundation_ok( $base, 'a', 'ask', 'Tea or coffee?', '--options', 'tea,coffee' );
  foundation_ok( $base, 'a', 'answer', '1', 'tea' );
  karr_ok( $b, 'sync', '--pull' );
  my $old = oid( $remote, $ref );
  foundation_ok( $base, 'a', 'answer', '1', 'coffee', '--force' );
  my $new = oid( $remote, $ref );
  isnt( $new, $old, 'fresh forced answer changes the remote OID' );
  is( yaml_load( payload( $remote, $ref ) )->{answer}, 'coffee', 'fresh force publishes coffee' );
  karr_ok( $b, 'sync', '--push' );
  is( oid( $remote, $ref ), $new, 'unchanged stale clone preserves answer OID' );
  is( yaml_load( payload( $remote, $ref ) )->{answer}, 'coffee', 'unchanged stale clone preserves coffee' );
};

subtest 'stale push cannot rerun a completed shell step' => sub {
  plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32';
  my ( $base, $remote ) = setup('chain');
  my $b = $base->child('b');
  my $target = $base->child('target');
  my $document = $base->child('chain.yml');
  $document->spew_utf8("steps:\n  - id: demo\n    kind: shell\n    repo: $target\n    command: echo ran >> demo-runs\n");
  foundation_ok( $base, 'a', 'plan', '--input', "$document" );
  karr_ok( $b, 'sync', '--pull' );
  my $ref = 'refs/karr-foundation/chain/step/demo';
  my $pending = oid( $remote, $ref );
  foundation_ok( $base, 'a', 'chain' );
  my $done = oid( $remote, $ref );
  isnt( $done, $pending, 'execution publishes a different step OID' );
  like( payload( $remote, $ref ), qr/done/, 'remote records completion' );
  karr_ok( $b, 'sync', '--push' );
  is( oid( $remote, $ref ), $done, 'stale push preserves completed step OID' );
  foundation_ok( $base, 'b', 'chain' );
  my $file = $target->child('demo-runs');
  my @runs = $file->exists ? $file->lines_utf8 : ();
  is( scalar @runs, 1, 'shell command actually executes once' );
};

subtest 'normal sync does not publish an unseen competing edit' => sub {
  my ( $base, $remote ) = setup('normal-sync');
  my $a = App::karr::Git->new( dir => ''.$base->child('a') );
  my $b = App::karr::Git->new( dir => ''.$base->child('b') );
  my $ref = 'refs/karr-foundation/log/normal-sync';
  $a->write_ref( $ref, 'initial' ) or BAIL_OUT('write sync fixture');
  karr_ok( $base->child('a'), 'sync' );
  karr_ok( $base->child('b'), 'sync' );
  $a->write_ref( $ref, 'published' ) or BAIL_OUT('write sync winner');
  $b->write_ref( $ref, 'stale edit' ) or BAIL_OUT('write stale sync edit');
  karr_ok( $base->child('a'), 'sync' );
  my $winner = oid( $remote, $ref );
  karr( $base->child('b'), 'sync' );
  is( oid( $remote, $ref ), $winner, 'normal sync keeps the published OID' );
  is( payload( $remote, $ref ), 'published', 'normal sync keeps the published payload' );
};

# Pause just before publication; the second real CLI runs in the same window.
# The wrapper forwards the push; the racing child cannot trigger it again.
my $hookdir = $work->child('hook');
$hookdir->mkpath;
$hookdir->child('FoundationRace.pm')->spew_utf8(<<'HOOK');
package FoundationRace;
use strict;
use warnings;
use App::karr::Git;
use TestShell ();
my $original = \&App::karr::Git::push_foundation;
my $fired;
{
  no warnings 'redefine';
  *App::karr::Git::push_foundation = sub {
    my ( $git ) = @_;
    if ( !$fired && $ENV{KARR_TEST_RACE_REF} ) {
      my $value = $git->read_ref( $ENV{KARR_TEST_RACE_REF} );
      if ( defined $value && $value =~ /$ENV{KARR_TEST_RACE_MATCH}/ ) {
        $fired = 1;
        local $ENV{KARR_TEST_RACE_REF};
        delete $ENV{KARR_TEST_RACE_REF};
        my $exit = system( $^X, '-I'.$ENV{KARR_TEST_ROOT}.'/lib',
          $ENV{KARR_TEST_ROOT}.'/bin/karr-foundation', '--config',
          $ENV{KARR_TEST_CONFIG}, split /\|/, $ENV{KARR_TEST_ARGS} );
        my $winning_oid = TestShell::capture( 'git', '-C', $ENV{KARR_TEST_REMOTE},
          'rev-parse', '--verify', $ENV{KARR_TEST_WIN_REF} );
        open my $oid_fh, '>', $ENV{KARR_TEST_WIN_OID} or die $!;
        print {$oid_fh} $winning_oid;
        close $oid_fh;
        open my $fh, '>', $ENV{KARR_TEST_RESULT} or die $!;
        print {$fh} $exit >> 8;
        close $fh;
      }
    }
    goto &$original;
  };
}
1;
HOOK

sub race_foundation {
  my ( $base, $ref, $match, $other, @outer ) = @_;
  local $ENV{PERL5LIB} = join $Config::Config{path_sep}, "$hookdir", $ENV{PERL5LIB};
  local $ENV{PERL5OPT} = $ENV{PERL5OPT}.' -MFoundationRace';
  local $ENV{KARR_TEST_ROOT} = $root;
  local $ENV{KARR_TEST_CONFIG} = ''.$base->child('b.yml');
  local $ENV{KARR_TEST_RESULT} = ''.$base->child('race-result');
  local $ENV{KARR_TEST_REMOTE} = ''.$base->child('origin.git');
  local $ENV{KARR_TEST_WIN_REF} = $ref;
  local $ENV{KARR_TEST_WIN_OID} = ''.$base->child('winning-oid');
  local $ENV{KARR_TEST_RACE_REF} = $ref;
  local $ENV{KARR_TEST_RACE_MATCH} = $match;
  local $ENV{KARR_TEST_ARGS} = join '|', @$other;
  my $result = foundation_process( $base, 'a', @outer );
  my $marker = $base->child('race-result');
  BAIL_OUT('racing command did not run') unless $marker->exists;
  is( $marker->slurp_utf8, '0', 'the competing CLI succeeded' );
  my $winning_oid = $base->child('winning-oid')->slurp_utf8;
  chomp $winning_oid;
  return ( $result, $winning_oid );
}

subtest 'competing answers cannot silently replace a published answer' => sub {
  my ( $base, $remote ) = setup('answer-race');
  foundation_ok( $base, 'a', 'ask', 'Tea or coffee?', '--options', 'tea,coffee' );
  karr_ok( $base->child('b'), 'sync', '--pull' );
  my $ref = 'refs/karr-foundation/questions/1/answer';
  my ( $result, $winning_oid ) = race_foundation( $base, $ref, 'answer:.*tea',
    [ 'answer', '1', 'coffee' ], 'answer', '1', 'tea' );
  isnt( $result->{exit}, 0, 'losing answer is not reported as success' );
  is( oid( $remote, $ref ), $winning_oid, 'the winning answer OID remains' );
  is( yaml_load( payload( $remote, $ref ) )->{answer}, 'coffee',
    'the first published answer remains on the remote' );
};

subtest 'competing step claims cannot both execute work' => sub {
  plan skip_all => 'karr-foundation cannot run agents on MSWin32' if $^O eq 'MSWin32';
  my ( $base, $remote ) = setup('claim-race');
  my $target = $base->child('target');
  my $document = $base->child('chain.yml');
  $document->spew_utf8("steps:\n  - id: demo\n    kind: shell\n    repo: $target\n    command: echo ran >> demo-runs\n");
  foundation_ok( $base, 'a', 'plan', '--input', "$document" );
  karr_ok( $base->child('b'), 'sync', '--pull' );
  my $ref = 'refs/karr-foundation/chain/step/demo';
  my ( $result, $winning_oid ) = race_foundation( $base, $ref, 'state:.*running', [ 'chain' ], 'chain' );
  is( oid( $remote, $ref ), $winning_oid, 'the completed winning step OID remains' );
  my $file = $target->child('demo-runs');
  my @runs = $file->exists ? $file->lines_utf8 : ();
  is( scalar @runs, 1, 'only the published claim runs the command' );
  is( yaml_load( payload( $remote, $ref ) )->{state}, 'done',
    'the winner remains completed on the remote' );
};

for my $transport (qw( default native )) {
  subtest "$transport guards competing fleet writes and tombstones" => sub {
    require_native_transport() if $transport eq 'native';
    local $ENV{KARR_NO_CLI_FALLBACK} = $transport eq 'native' ? 1 : 0;
    my ( $base, $remote ) = setup("transport-$transport");
    my $a = App::karr::Git->new( dir => ''.$base->child('a') );
    my $b = App::karr::Git->new( dir => ''.$base->child('b') );
    my $ref = 'refs/karr-foundation/log/contended';
    $a->write_ref( $ref, 'initial' ) or BAIL_OUT('write initial');
    if ( $transport eq 'native' ) {
      my $trace = $base->child('native.trace');
      local $ENV{GIT_TRACE} = "$trace";
      $a->push_foundation or BAIL_OUT('publish initial');
      my $trace_text = $trace->exists ? $trace->slurp_utf8 : '';
      unlike( $trace_text, qr/trace: built-in: git '?push'?\b/,
        'native-only push did not invoke git push CLI' );
    }
    else {
      $a->push_foundation or BAIL_OUT('publish initial');
    }
    $b->pull_foundation or BAIL_OUT('pull initial');
    $a->write_ref( $ref, 'winner' ) or BAIL_OUT('write winner');
    $b->write_ref( $ref, 'loser' ) or BAIL_OUT('write loser');
    $a->push_foundation or BAIL_OUT('publish winner');
    my $winning_oid = oid( $remote, $ref );
    ok( !$b->push_foundation, 'a stale competing update is reported' );
    is( oid( $remote, $ref ), $winning_oid, 'competing update leaves winner OID' );
    is( payload( $remote, $ref ), 'winner', 'competing update leaves winner payload' );

    ( $base, $remote ) = setup("create-$transport");
    $a = App::karr::Git->new( dir => ''.$base->child('a') );
    $b = App::karr::Git->new( dir => ''.$base->child('b') );
    my $created = 'refs/karr-foundation/log/created';
    $a->write_ref( $created, 'created by a' ) or BAIL_OUT('write creation a');
    $b->write_ref( $created, 'created by b' ) or BAIL_OUT('write creation b');
    $a->push_foundation or BAIL_OUT('publish creation a');
    my $created_oid = oid( $remote, $created );
    ok( !$b->push_foundation, 'a competing creation is reported' );
    is( oid( $remote, $created ), $created_oid, 'create-only guard preserves OID' );
    is( payload( $remote, $created ), 'created by a', 'create-only guard preserves payload' );

    ( $base, $remote ) = setup("delete-$transport");
    $a = App::karr::Git->new( dir => ''.$base->child('a') );
    $b = App::karr::Git->new( dir => ''.$base->child('b') );
    my $deleted = 'refs/karr-foundation/log/deleted';
    my $unrelated = 'refs/karr-foundation/log/unrelated';
    $a->write_ref( $unrelated, 'keep' ) or BAIL_OUT('write unrelated ref');
    $a->write_ref( $deleted, 'before' ) or BAIL_OUT('write deletion fixture');
    $a->push_foundation or BAIL_OUT('publish deletion fixture');
    $b->pull_foundation or BAIL_OUT('pull deletion fixture');
    $a->write_ref( $deleted, 'changed before delete' ) or BAIL_OUT('write changed ref');
    $b->delete_ref($deleted) or BAIL_OUT('delete stale ref');
    $a->push_foundation or BAIL_OUT('publish changed ref');
    my $changed_oid = oid( $remote, $deleted );
    ok( !$b->push_foundation, 'stale deletion is reported' );
    is( oid( $remote, $deleted ), $changed_oid, 'stale tombstone cannot delete changed ref' );
    is( payload( $remote, $deleted ), 'changed before delete', 'changed payload survives deletion race' );
    ok( scalar( $b->list_refs('refs/karr-local/foundation-deleted/') ), 'rejected tombstone is retained' );
    my $fresh = 'refs/karr-foundation/log/fresh';
    $a->write_ref( $fresh, 'remove' ) or BAIL_OUT('write fresh deletion');
    $a->push_foundation or BAIL_OUT('publish fresh deletion fixture');
    $a->delete_ref($fresh) or BAIL_OUT('fresh delete');
    ok( $a->push_foundation, 'fresh deletion publishes' );
    ok( !defined oid( $remote, $fresh ), 'fresh deletion reaches remote' );
    is( scalar( $a->list_refs('refs/karr-local/foundation-deleted/') ), 0, 'accepted tombstone clears' );
    is( payload( $remote, $unrelated ), 'keep', 'unrelated remote ref survives deletion' );
  };
}

subtest 'non-atomic partial fleet push mirrors only accepted refs' => sub {
  plan skip_all => 'requires a POSIX executable receive hook' if $^O eq 'MSWin32';
  my ( $base, $remote ) = setup('partial');
  my $dir = $base->child('a');
  my $git = App::karr::Git->new( dir => "$dir" );
  my $rootref = 'refs/karr-foundation/log/';
  my $mirror = 'refs/karr-local/foundation-remote/origin/log/';
  my $tombs = 'refs/karr-local/foundation-deleted/log/';
  for my $name (qw( good bad delok delbad )) {
    $git->write_ref( $rootref.$name, "old $name" ) or BAIL_OUT('write partial fixture');
  }
  $git->push_foundation or BAIL_OUT('publish partial fixture');
  my $bad_before = oid( $remote, $rootref.'bad' );
  my $delbad_before = oid( $remote, $rootref.'delbad' );
  required( 'disable atomic', 'git', '-C', "$remote", 'config', 'receive.advertiseAtomic', 'false' );
  my $hook = $remote->child('hooks/update');
  $hook->spew_raw(<<'HOOK');
#!/bin/sh
case "$1" in
  refs/karr-foundation/log/bad|refs/karr-foundation/log/delbad) exit 1 ;;
esac
exit 0
HOOK
  chmod 0755, "$hook" or BAIL_OUT('chmod update hook');
  $git->write_ref( $rootref.'good', 'new good' ) or BAIL_OUT('write good');
  $git->write_ref( $rootref.'bad', 'new bad' ) or BAIL_OUT('write bad');
  $git->delete_ref( $rootref.'delok' ) or BAIL_OUT('delete delok');
  $git->delete_ref( $rootref.'delbad' ) or BAIL_OUT('delete delbad');
  my $trace = $base->child('git.trace');
  local $ENV{GIT_TRACE} = "$trace";
  local $ENV{KARR_NO_CLI_FALLBACK} = 0;
  ok( !$git->push_foundation, 'a partially refused push reports failure' );
  my $trace_text = $trace->exists ? $trace->slurp_utf8 : '';
  like( $trace_text, qr/trace: built-in: git '?push'?\b/, 'default guarded push actually used git CLI' );
  my $good = oid( $dir, $rootref.'good' );
  is( oid( $remote, $rootref.'good' ), $good, 'accepted update reached remote' );
  is( oid( $dir, $mirror.'good' ), $good, 'accepted update is mirrored' );
  is( oid( $remote, $rootref.'bad' ), $bad_before, 'refused update did not land' );
  is( oid( $dir, $mirror.'bad' ), $bad_before, 'refused update is not mirrored' );
  ok( !defined oid( $remote, $rootref.'delok' ), 'accepted deletion reached remote' );
  ok( !defined oid( $dir, $mirror.'delok' ), 'accepted deletion clears mirror' );
  ok( !defined oid( $dir, $tombs.'delok' ), 'accepted deletion clears tombstone' );
  is( oid( $remote, $rootref.'delbad' ), $delbad_before, 'refused deletion did not land' );
  is( oid( $dir, $mirror.'delbad' ), $delbad_before, 'refused deletion retains mirror' );
  ok( defined oid( $dir, $tombs.'delbad' ), 'refused deletion retains tombstone' );
  unlink "$hook" or BAIL_OUT('remove test hook');
  ok( $git->push_foundation, 'retry publishes only previously refused work' );
  is( oid( $remote, $rootref.'bad' ), oid( $dir, $rootref.'bad' ), 'retry publishes refused update' );
  ok( !defined oid( $remote, $rootref.'delbad' ), 'retry publishes refused deletion' );
};

done_testing;
