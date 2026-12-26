#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use TestKarr qw( run_karr );
use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use App::karr::Encoding qw( from_octets json_decode );

my $tmp = path( tempdir( CLEANUP => 1 ) );
my $source = $tmp->child('source');
my $target = $tmp->child('target');
my $outside = $tmp->child('outside');
$_->mkpath for ( $source, $target, $outside );
for my $repo ( $source, $target ) {
  is( system( 'git', 'init', '-q', "$repo" ), 0, 'initialize independent repository' );
}
$target->child('nested')->mkpath;

sub check_name {
  my ( $label, $cwd, $want, @args ) = @_;
  my $rv = run_karr( "$cwd", @args );
  is( $rv->{exit}, 0, "$label succeeds" ) or diag $rv->{stderr};
  is( $rv->{stdout}, "$want\n", "$label uses selected checkout" );
}

check_name( 'no flag', $source, 'source', 'agent-name' );
check_name( 'root absolute', $source, 'target', '--dir', "$target", 'agent-name' );
check_name( 'command absolute', $source, 'target', 'agent-name', '--dir', "$target" );
check_name( 'root relative subdirectory', $source, 'target', '--dir', '../target/nested', 'agent-name' );
check_name( 'command relative alias', $source, 'target', 'agentname', '--dir', '../target/nested' );
check_name( 'outside git fallback', $outside, 'outside', 'agent-name' );

for my $args (
  [ '--dir', "$target", 'agent-name', '--json' ],
  [ 'agentname', '--dir', '../target/nested', '--json' ],
) {
  my $rv = run_karr( "$source", @$args );
  is( $rv->{exit}, 0, 'JSON form succeeds' ) or diag $rv->{stderr};
  my $data = eval { json_decode( from_octets( $rv->{stdout} ) ) };
  is_deeply( $data, { name => 'target' }, 'JSON names selected checkout' );
}
for my $args (
  [ '--dir', "$target", 'agent-name', '--unique' ],
  [ 'agentname', '--dir', '../target/nested', '--unique' ],
) {
  my $rv = run_karr( "$source", @$args );
  is( $rv->{exit}, 0, 'unique form succeeds' ) or diag $rv->{stderr};
  like( $rv->{stdout}, qr/\Atarget-[a-z0-9]+\n\z/, 'unique name starts with selected checkout' );
}

done_testing;
