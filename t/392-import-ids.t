#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestKarr qw( run_karr );
use TestSandbox;
use TestShell;
use File::Temp qw( tempdir );
use Path::Tiny qw( path );

my $home = tempdir( CLEANUP => 1 );
local $ENV{HOME} = $home;
local $ENV{USERPROFILE} = $home;
local $ENV{GIT_CONFIG_NOSYSTEM} = 1;

sub cli {
  my ( $repo, @args ) = @_;
  return run_karr( $repo, '--dir', $repo, @args );
}

sub refs {
  my ( $repo ) = @_;
  my $output = TestShell::capture( 'git', '-C', $repo, 'for-each-ref',
    '--format=%(refname) %(objectname)', 'refs/karr/', 'refs/karr-local/deleted/' );
  BAIL_OUT('could not snapshot refs') if $? != 0;
  my %refs = map { split / /, $_, 2 } grep { length } split /\n/, $output;
  BAIL_OUT('ref snapshot is empty or lacks board config') unless $refs{'refs/karr/config'};
  return \%refs;
}

sub fixture {
  my $work = path( tempdir( CLEANUP => 1 ) );
  my $repo = $work->child('repo');
  my $remote = $work->child('remote.git');
  my $view = $work->child('view');
  system( 'git', 'init', '-q', "$repo" ) == 0 or BAIL_OUT('git init');
  system( 'git', 'init', '-q', '--bare', "$remote" ) == 0 or BAIL_OUT('git init bare');
  system( 'git', '-C', "$repo", 'config', 'user.email', 'test@example.test' ) == 0 or BAIL_OUT('git config');
  system( 'git', '-C', "$repo", 'config', 'user.name', 'Test' ) == 0 or BAIL_OUT('git config');
  system( 'git', '-C', "$repo", 'remote', 'add', 'origin', "$remote" ) == 0 or BAIL_OUT('git remote');
  for my $args ( [ 'init', '--name', 'Before' ], map { [ 'create', $_ ] } qw( First Second Third ) ) {
    my $r = cli( "$repo", @$args );
    BAIL_OUT( 'setup: '.$r->{stderr} ) if $r->{exit};
  }
  my $r = cli( "$repo", 'materialize', "$view" );
  BAIL_OUT( 'materialize: '.$r->{stderr} ) if $r->{exit};
  return ( "$repo", "$remote", $view );
}

subtest 'a single nonnumeric ID cannot replace a card' => sub {
  my ( $repo, $remote, $view ) = fixture();
  my $file = $view->child('tasks')->child('002-second.md');
  ( my $text = $file->slurp_utf8 ) =~ s/^id: 2$/id: abc/m or BAIL_OUT('fixture has no id');
  $file->spew_utf8($text);
  my $before = refs($repo);
  my $remote_before = refs($remote);
  my $r = cli( $repo, 'import', "$view", '--yes' );
  isnt( $r->{exit}, 0, 'nonnumeric ID is rejected' );
  like( $r->{stderr}, qr/002-second\.md/, 'the file is named' );
  unlike( $r->{stderr}, qr/isn't numeric/, 'no raw numeric warning' );
  unlike( $r->{stdout}.$r->{stderr}, qr/Imported \d+ task/, 'no success payload' );
  is_deeply( refs($repo), $before, 'local refs and tombstones unchanged' );
  is_deeply( refs($remote), $remote_before, 'bare remote refs unchanged' );
};

subtest 'a boolean ID cannot replace a card' => sub {
  my ( $repo, $remote, $view ) = fixture();
  my $tasks = $view->child('tasks');
  $tasks->child('001-first.md')->remove;
  my $file = $tasks->child('002-second.md');
  ( my $text = $file->slurp_utf8 ) =~ s/^id: 2$/id: true/m or BAIL_OUT('fixture has no id');
  $file->spew_utf8($text);
  my $before = refs($repo);
  my $remote_before = refs($remote);
  my $r = cli( $repo, 'import', "$view", '--yes' );
  isnt( $r->{exit}, 0, 'boolean ID is rejected' );
  like( $r->{stderr}, qr/002-second\.md/, 'the file is named' );
  unlike( $r->{stdout}.$r->{stderr}, qr/Imported \d+ task/, 'no success payload' );
  is_deeply( refs($repo), $before, 'local refs and tombstones unchanged' );
  is_deeply( refs($remote), $remote_before, 'bare remote refs unchanged' );
};

subtest 'invalid IDs are all named and the whole import is atomic' => sub {
  my ( $repo, $remote, $view ) = fixture();
  my $tasks = $view->child('tasks');
  my $first = $tasks->child('001-first.md');
  my $base = $first->slurp_utf8;
  ( my $changed = $base ) =~ s/^title: First$/title: Changed/m;
  $first->spew_utf8($changed);
  $tasks->child('003-third.md')->remove;
  my $cfg = $view->child('config.yml');
  ( my $config = $cfg->slurp_utf8 ) =~ s/Before/After/g;
  $cfg->spew_utf8($config);
  my %bad = ( abc => 'abc', zero => '0', leading => '01', negative => '-1', fraction => '1.5', sequence => '[1, 2]', mapping => '{x: 1}', missing => undef );
  my @files;
  my $n = 10;
  for my $label ( sort keys %bad ) {
    my $file = sprintf '%03d-%s.md', $n++, $label;
    my $text = $base;
    my $replacement = defined $bad{$label} ? 'id: '.$bad{$label} : '';
    $text =~ s/^id: 1$/$replacement/m or BAIL_OUT('fixture has no id');
    $tasks->child($file)->spew_utf8($text);
    push @files, $file;
  }
  my $before = refs($repo);
  my $remote_before = refs($remote);
  my $r = cli( $repo, 'import', "$view", '--yes' );
  isnt( $r->{exit}, 0, 'invalid IDs reject the import' );
  like( $r->{stderr}, qr/\Q$_\E/, "names $_" ) for @files;
  unlike( $r->{stderr}, qr/(?:isn't numeric|uninitialized value|ARRAY\(0x|HASH\(0x)/, 'no raw Perl warnings' );
  unlike( $r->{stdout}.$r->{stderr}, qr/Imported \d+ task/, 'no success payload' );
  is_deeply( refs($repo), $before, 'all board and tombstone OIDs unchanged locally' );
  is_deeply( refs($remote), $remote_before, 'all remote board OIDs unchanged' );

  $tasks->child($_)->remove for @files;
  my $fixed = cli( $repo, 'import', "$view", '--yes' );
  is( $fixed->{exit}, 0, 'corrected view imports' ) or diag $fixed->{stderr};
  like( cli( $repo, 'show', '1' )->{stdout}, qr/Changed/, 'valid edit imported' );
  isnt( cli( $repo, 'show', '3' )->{exit}, 0, 'intentional removal imported' );
};

for my $count ( 2, 3 ) {
  subtest "$count files with the same ID are refused" => sub {
    my ( $repo, $remote, $view ) = fixture();
    my $tasks = $view->child('tasks');
    my $first = $tasks->child('001-first.md');
    my $base = $first->slurp_utf8;
    my @names = ( '001-first.md' );
    if ( $count == 2 ) {
      my $file = $tasks->child('002-second.md');
      ( my $text = $file->slurp_utf8 ) =~ s/^id: 2$/id: 1/m or BAIL_OUT('fixture has no id');
      $file->spew_utf8($text);
      push @names, '002-second.md';
    } else {
      for my $n ( 2 .. $count ) {
        my $name = sprintf '001-duplicate-%d.md', $n;
        $tasks->child($name)->spew_utf8($base);
        push @names, $name;
      }
    }
    $tasks->child('003-third.md')->remove;
    my $cfg = $view->child('config.yml');
    ( my $config = $cfg->slurp_utf8 ) =~ s/Before/After/g;
    $cfg->spew_utf8($config);
    my $before = refs($repo);
    my $remote_before = refs($remote);
    my $r = cli( $repo, 'import', "$view", '--yes' );
    isnt( $r->{exit}, 0, 'duplicate ID refuses import' );
    like( $r->{stderr}, qr/\Q$_\E/, "names $_" ) for @names;
    like( $r->{stderr}, qr/\b1\b/, 'names the ambiguous ID' );
    unlike( $r->{stdout}.$r->{stderr}, qr/Imported \d+ task/, 'no success payload' );
    is_deeply( refs($repo), $before, 'local board and tombstone OIDs unchanged' );
    is_deeply( refs($remote), $remote_before, 'remote OIDs unchanged' );
  };
}

done_testing;
