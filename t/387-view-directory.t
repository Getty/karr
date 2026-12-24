#!/usr/bin/env perl
# t/387-view-directory.t
#
# `karr materialize DIR` and `karr import DIR --yes` name the directory of the
# file view. materialize never overwrites a config.yml or a card that is
# already there unless --force says so, and neither it nor `karr init` touches
# a .gitignore.

use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestKarr qw( run_karr );
use File::Temp qw( tempdir );
use JSON::MaybeXS qw( decode_json );
use Path::Tiny qw( path );

use App::karr::Git;

sub _init_repo {
  my $repo = tempdir( CLEANUP => 1 );
  system( 'git', 'init', '-q', $repo ) == 0 or BAIL_OUT('git init failed');
  system( 'git', '-C', $repo, 'config', 'user.email', 'test@example.com' ) == 0
    or BAIL_OUT('git config failed');
  system( 'git', '-C', $repo, 'config', 'user.name', 'Test User' ) == 0
    or BAIL_OUT('git config failed');
  return path($repo);
}

sub _init_board {
  my (@titles) = @_;
  my $repo = _init_repo();
  is( run_karr( "$repo", 'init', '--name', 'View' )->{exit}, 0, 'board initialized' );
  is( run_karr( "$repo", 'create', $_ )->{exit}, 0, "created: $_" ) for @titles;
  return $repo;
}

sub _title {
  my ( $repo, $id ) = @_;
  return App::karr::Git->new( dir => "$repo" )->load_task_ref($id)->title;
}

sub _last_line {
  my ($text) = @_;
  my @lines = grep { length } split /\n/, $text;
  return $lines[-1];
}

sub _retitle {
  my ( $view, $from, $to ) = @_;
  my ($card) = $view->child('tasks')->children(qr/\.md\z/);
  ( my $text = $card->slurp_utf8 ) =~ s/^title: \Q$from\E$/title: $to/m;
  $card->spew_utf8($text);
}

subtest 'the directory is a required argument' => sub {
  my $repo = _init_board('A card');

  for my $case (
    [ [ 'materialize' ],     '  karr materialize ../board' ],
    [ [ 'import', '--yes' ], '  karr import ../board --yes' ],
    [ ['import'],            '  karr import ../board --yes' ],
    )
  {
    my ( $argv, $hint ) = @$case;
    my $rv = run_karr( "$repo", @$argv );
    is( $rv->{exit}, 2, "@$argv is a usage error" );
    like( $rv->{stderr}, qr/\AUsage: karr $argv->[0] DIR/, 'naming the argument' );
    is( _last_line( $rv->{stderr} ), $hint, 'the last line is a runnable command' );
  }
  ok( !$repo->child('tasks')->exists,      'no tasks/ written' );
  ok( !$repo->child('config.yml')->exists, 'no config.yml written' );
};

subtest 'more than one argument is refused' => sub {
  my $repo = _init_board('A card');
  for my $argv ( [ 'materialize', 'a', 'b' ], [ 'import', 'a', 'b', '--yes' ] ) {
    my $rv = run_karr( "$repo", @$argv );
    is( $rv->{exit}, 2, "@$argv is a usage error" );
    like( $rv->{stderr}, qr/unexpected extra argument: 'b'/, 'naming the surplus one' );
  }
  ok( !$repo->child('a')->exists, 'nothing written' );
};

subtest 'an untracked foreign config.yml is never overwritten' => sub {
  my $repo = _init_board('A card');
  my $view = $repo->child('view');
  $view->mkpath;
  $view->child('config.yml')->spew_raw("service: payments\r\n");

  my $rv = run_karr( "$repo", 'materialize', 'view' );
  is( $rv->{exit}, 1, 'refused' );
  like( $rv->{stderr}, qr/^  config\.yml$/m, 'the file is named' );
  is( _last_line( $rv->{stderr} ), '  karr materialize view --force',
    'the last line is the way through' );
  is( $view->child('config.yml')->slurp_raw, "service: payments\r\n", 'byte-identical' );
  ok( !$view->child('tasks')->exists, 'not even tasks/ was created' );
};

subtest 'an untracked foreign card is never overwritten or swept' => sub {
  my $repo = _init_board('A card');
  my $view = $repo->child('view');
  $view->child('tasks')->mkpath;
  # The very name the board's card would take, and another one.
  $view->child( 'tasks', '001-a-card.md' )->spew_raw("mine\n");
  $view->child( 'tasks', '042-other.md' )->spew_raw("also mine\n");

  my $rv = run_karr( "$repo", 'materialize', 'view' );
  is( $rv->{exit}, 1, 'refused' );
  like( $rv->{stderr}, qr{^  tasks/001-a-card\.md$}m, 'the first card is named' );
  like( $rv->{stderr}, qr{^  tasks/042-other\.md$}m,  'and the second' );
  is( $view->child( 'tasks', '001-a-card.md' )->slurp_raw, "mine\n",    'untouched' );
  is( $view->child( 'tasks', '042-other.md' )->slurp_raw,  "also mine\n", 'untouched' );
  ok( !$view->child('config.yml')->exists, 'no config.yml written' );
};

subtest '--force replaces the view and leaves other files alone' => sub {
  my $repo = _init_board('A card');
  my $view = $repo->child('view');
  $view->child('tasks')->mkpath;
  $view->child('config.yml')->spew_raw("service: payments\n");
  $view->child( 'tasks', '042-old.md' )->spew_raw("old\n");
  $view->child( 'tasks', 'runbook.md' )->spew_raw("runbook\n");
  $view->child('notes.txt')->spew_raw("notes\n");

  my $rv = run_karr( "$repo", 'materialize', 'view', '--force' );
  is( $rv->{exit}, 0, 'goes through' ) or diag $rv->{stderr};
  like( $view->child('config.yml')->slurp_utf8, qr/View/, 'config.yml replaced' );
  ok( !$view->child( 'tasks', '042-old.md' )->exists,   'the old card is gone' );
  ok( $view->child( 'tasks', '001-a-card.md' )->exists, 'the board card is there' );
  is( $view->child( 'tasks', 'runbook.md' )->slurp_raw, "runbook\n", 'other file in tasks/ kept' );
  is( $view->child('notes.txt')->slurp_raw, "notes\n", 'other file in DIR kept' );
};

subtest 'other files alone do not stop materialize' => sub {
  my $repo = _init_board('A card');
  my $view = $repo->child('view');
  $view->child('tasks')->mkpath;
  $view->child( 'tasks', 'runbook.md' )->spew_raw("runbook\n");

  my $rv = run_karr( "$repo", 'materialize', 'view' );
  is( $rv->{exit}, 0, 'materialize succeeds' ) or diag $rv->{stderr};
  is( $view->child( 'tasks', 'runbook.md' )->slurp_raw, "runbook\n", 'kept' );
};

subtest 'a DIR that is a file is refused' => sub {
  my $repo = _init_board('A card');
  $repo->child('view')->spew_raw("a file\n");
  my $rv = run_karr( "$repo", 'materialize', 'view', '--force' );
  is( $rv->{exit}, 1, 'refused' );
  like( $rv->{stderr}, qr/view exists and is not a directory/, 'saying why' );
  is( $repo->child('view')->slurp_raw, "a file\n", 'untouched' );
};

# False where the platform or the filesystem has no symlinks.
sub _symlink {
  my ( $target, $link ) = @_;
  return eval { symlink( "$target", "$link" ) } && -l "$link";
}

subtest '--force replaces a symlinked config.yml, not its target' => sub {
  my $repo = _init_board('A card');
  my $view = $repo->child('view');
  $view->mkpath;
  my $target = $repo->child('theirs.yml');
  $target->spew_raw("theirs\n");
  plan skip_all => 'no symlinks here' unless _symlink( $target, $view->child('config.yml') );

  is( run_karr( "$repo", 'materialize', 'view' )->{exit}, 1, 'refused without --force' );
  is( run_karr( "$repo", 'materialize', 'view', '--force' )->{exit}, 0, '--force goes through' );
  is( $target->slurp_raw, "theirs\n", 'the target is untouched' );
  ok( !-l $view->child('config.yml')->stringify, 'the link is replaced by a file' );

  $view = $repo->child('dangling');
  $view->mkpath;
  my $nowhere = $repo->child('nowhere.yml');
  ok( _symlink( $nowhere, $view->child('config.yml') ), 'a dangling link' );
  is( run_karr( "$repo", 'materialize', 'dangling', '--force' )->{exit}, 0, '--force' );
  ok( !$nowhere->exists, 'its target was not created' );
  ok( !-l $view->child('config.yml')->stringify && $view->child('config.yml')->is_file,
    'a real config.yml is there' );
};

subtest 'a directory where a file belongs is refused before any write' => sub {
  my $repo = _init_board('A card');
  my $view = $repo->child('view');
  $view->child('config.yml')->mkpath;

  for my $force ( [], ['--force'] ) {
    my $rv = run_karr( "$repo", 'materialize', 'view', @$force );
    is( $rv->{exit}, 1, "config.yml/ refused @$force" );
    like( $rv->{stderr}, qr{view/config\.yml is a directory}, 'saying why' );
  }
  is( scalar $view->child('config.yml')->children, 0, 'nothing put inside it' );
  ok( !$view->child('tasks')->exists, 'no tasks/ written' );

  $view = $repo->child('cards');
  $view->child( 'tasks', '007-x.md' )->mkpath;
  $view->child('config.yml')->spew_raw("theirs\n");
  my $rv = run_karr( "$repo", 'materialize', 'cards', '--force' );
  is( $rv->{exit}, 1, 'a card that is a directory is refused' );
  like( $rv->{stderr}, qr{cards/tasks/007-x\.md is a directory}, 'saying why' );
  is( $view->child('config.yml')->slurp_raw, "theirs\n", 'config.yml not replaced first' );
};

subtest 'a directory that cannot be created is a clean message' => sub {
  my $repo = _init_board('A card');
  $repo->child('afile')->spew_raw("a file\n");
  my @cases = ('afile/view');
  push @cases, 'dangling' if _symlink( $repo->child('nowhere'), $repo->child('dangling') );
  $repo->child('view')->mkpath;
  push @cases, 'view' if _symlink( $repo->child('gone'), $repo->child( 'view', 'tasks' ) );

  for my $dir (@cases) {
    my $rv = run_karr( "$repo", 'materialize', $dir, '--force' );
    is( $rv->{exit}, 1, "$dir: refused" );
    like( $rv->{stderr}, qr/\ACould not create /, 'saying what failed' );
    unlike( $rv->{stderr}, qr/BoardStore| line \d+/, 'without a module location' );
  }
  ok( !$repo->child('nowhere')->exists && !$repo->child('gone')->exists, 'no target created' );
  ok( !$repo->child( 'view', 'config.yml' )->exists, 'no config.yml written' );
};

subtest 'suggestions for a DIR with a leading dash run as printed' => sub {
  my $repo = _init_board('A card');
  is( run_karr( "$repo", 'materialize', './-dash' )->{exit}, 0, 'materialize' );

  my $rv = run_karr( "$repo", 'materialize', './-dash' );
  is( _last_line( $rv->{stderr} ), '  karr materialize ./-dash --force', 'materialize' );
  $rv = run_karr( "$repo", 'import', '--', '-dash' );
  is( _last_line( $rv->{stderr} ), '  karr import ./-dash --yes', 'import without --yes' );
  $rv = run_karr( "$repo", 'import', '--yes', '--', '-nowhere' );
  is( _last_line( $rv->{stderr} ), '  karr materialize ./-nowhere', 'import without a view' );
  $_->remove for $repo->child('-dash', 'tasks')->children;
  $rv = run_karr( "$repo", 'import', '--yes', '--', '-dash' );
  like( $rv->{stderr}, qr{^  karr materialize \./-dash$}m, 'import of an empty view' );

  is( run_karr( "$repo", 'materialize', './-dash', '--force' )->{exit}, 0, 'and it runs' );
};

# A filesystem that ignores case holds 001-a-card.md under 001-a-card.MD, which
# the scan for old cards does not list. Blinding the scan shows the same on any
# filesystem: every path about to be written is asked for itself.
subtest 'a path materialize writes is protected even when the card scan misses it' => sub {
  plan skip_all => 'needs the in-process runner' if $ENV{KARR_TEST_SUBPROC};
  my $repo = _init_board('A card');
  my $card = $repo->child( 'view', 'tasks', '001-a-card.md' );
  $card->parent->mkpath;
  $card->spew_raw("mine\n");

  no warnings 'redefine';
  local *App::karr::BoardStore::_materialized_cards = sub { return };
  my $rv = run_karr( "$repo", 'materialize', 'view' );
  is( $rv->{exit}, 1, 'refused' );
  like( $rv->{stderr}, qr{^  tasks/001-a-card\.md$}m, 'named' );
  is( $card->slurp_raw, "mine\n", 'untouched' );
};

subtest 'other case on a filesystem that ignores it' => sub {
  my $repo = _init_board('A card');
  my $view = $repo->child('view');
  $view->child('tasks')->mkpath;
  $view->child('Config.YML')->spew_raw("theirs\n");
  plan skip_all => 'this filesystem tells the cases apart' unless $view->child('config.yml')->exists;
  is( run_karr( "$repo", 'materialize', 'view' )->{exit}, 1, 'Config.YML stops it' );
  $view->child('Config.YML')->remove;
  $view->child( 'tasks', '001-a-card.MD' )->spew_raw("mine\n");
  is( run_karr( "$repo", 'materialize', 'view' )->{exit}, 1, 'so does 001-a-card.MD' );
  is( $view->child( 'tasks', '001-a-card.MD' )->slurp_raw, "mine\n", 'untouched' );
};

subtest 'init and materialize leave .gitignore alone' => sub {
  my $repo = _init_repo();
  is( run_karr( "$repo", 'init', '--name', 'Bare' )->{exit}, 0, 'init' );
  ok( !$repo->child('.gitignore')->exists, 'init creates none' );
  is( run_karr( "$repo", 'materialize', 'view' )->{exit}, 0, 'materialize' );
  ok( !$repo->child('.gitignore')->exists,            'materialize creates none' );
  ok( !$repo->child( 'view', '.gitignore' )->exists, 'none in DIR either' );

  $repo = _init_repo();
  my $ignore = "*.log\r\nbuild/";    # no final newline, CRLF: kept as bytes
  $repo->child('.gitignore')->spew_raw($ignore);
  my $init = run_karr( "$repo", 'init', '--name', 'Kept' );
  is( $init->{exit}, 0, 'init' );
  unlike( $init->{stdout}, qr/gitignore/, 'init does not mention it' );
  is( run_karr( "$repo", 'materialize', '.' )->{exit}, 0, 'materialize into the root' );
  is( $repo->child('.gitignore')->slurp_raw, $ignore, 'byte-identical' );
};

subtest 'init --json reports the board only' => sub {
  my $repo = _init_repo();
  my $rv   = run_karr( "$repo", 'init', '--name', 'J', '--json' );
  is( $rv->{exit}, 0, 'init' );
  is_deeply( decode_json( $rv->{stdout} ), { board => { name => 'J' } }, 'no gitignore key' );
};

subtest 'round trip with DIR outside the repository' => sub {
  my $repo = _init_board('Before');
  my $view = path( tempdir( CLEANUP => 1 ) )->child( 'deep', 'view' );

  my $rv = run_karr( "$repo", 'materialize', "$view" );
  is( $rv->{exit}, 0, 'materialize creates DIR' ) or diag $rv->{stderr};
  like( $rv->{stderr}, qr/\QMaterialized 1 task(s) to $view\E$/m, 'and names it' );
  ok( !$repo->child('tasks')->exists, 'nothing in the repository' );

  _retitle( $view, 'Before', 'After' );
  $rv = run_karr( "$repo", 'import', "$view", '--yes' );
  is( $rv->{exit}, 0, 'import' ) or diag $rv->{stderr};
  like( $rv->{stderr}, qr/\Qfrom $view\E/, 'naming DIR' );
  is( _title( $repo, 1 ), 'After', 'the edit landed' );
};

subtest 'DIR is relative to the current directory, not to the repository' => sub {
  my $repo = _init_board('Before');
  my $sub  = $repo->child( 'src', 'lib' );
  $sub->mkpath;

  is( run_karr( "$sub", 'materialize', '../view' )->{exit}, 0, 'materialize from below' );
  my $view = $repo->child( 'src', 'view' );
  ok( $view->child('config.yml')->exists, 'written next to the current directory' );
  _retitle( $view, 'Before', 'After' );
  is( run_karr( "$sub", 'import', '../view', '--yes' )->{exit}, 0, 'import from below' );
  is( _title( $repo, 1 ), 'After', 'the edit landed' );

  my $elsewhere = path( tempdir( CLEANUP => 1 ) );
  my $rv = run_karr( "$elsewhere", '--dir', "$repo", 'materialize', 'here' );
  is( $rv->{exit}, 0, '--dir names the board' ) or diag $rv->{stderr};
  ok( $elsewhere->child( 'here', 'config.yml' )->exists, 'DIR stays relative to cwd' );
  ok( !$repo->child('here')->exists, 'and not to --dir' );
  is( run_karr( "$elsewhere", 'import', 'here', '--yes', '--dir', "$repo" )->{exit},
    0, 'import likewise' );
};

subtest 'a DIR with a space' => sub {
  my $repo = _init_board('Before');
  my $view = $repo->child('my board');

  is( run_karr( "$repo", 'materialize', 'my board' )->{exit}, 0, 'materialize' );
  my $rv = run_karr( "$repo", 'materialize', 'my board' );
  is( $rv->{exit}, 1, 'a second run needs --force, its own view included' );
  is( _last_line( $rv->{stderr} ), "  karr materialize 'my board' --force", 'quoted' );

  $rv = run_karr( "$repo", 'import', 'my board' );
  is( _last_line( $rv->{stderr} ), "  karr import 'my board' --yes", 'quoted here too' );
  _retitle( $view, 'Before', 'After' );
  is( run_karr( "$repo", 'import', 'my board', '--yes' )->{exit}, 0, 'import' );
  is( _title( $repo, 1 ), 'After', 'the edit landed' );
};

subtest 'import refuses a missing or empty view before touching a ref' => sub {
  my $repo = _init_board('Survivor');

  my $rv = run_karr( "$repo", 'import', 'nowhere', '--yes' );
  is( $rv->{exit}, 1, 'missing DIR refused' );
  like( $rv->{stderr}, qr/\Qfound at nowhere (no tasks\/ directory)\E/, 'naming DIR' );
  is( _last_line( $rv->{stderr} ), '  karr materialize nowhere', 'suggestion carries DIR' );

  $repo->child( 'view', 'tasks' )->mkpath;
  $rv = run_karr( "$repo", 'import', 'view', '--yes' );
  is( $rv->{exit}, 1, 'empty view refused' );
  like( $rv->{stderr}, qr{view/tasks -- the file view is empty}, 'naming DIR' );
  like( $rv->{stderr}, qr/^  karr materialize view$/m, 'suggestion carries DIR' );
  is( _title( $repo, 1 ), 'Survivor', 'the board is intact' );
};

done_testing;
