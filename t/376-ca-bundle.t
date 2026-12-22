#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
require_git_c();
use File::Temp qw( tempdir );

use App::karr::Git;

# The Windows and macOS binaries carry a CA bundle as karr-cacert.pem on @INC
# (k363, k378), since their libgit2 finds no CA store for HTTPS. karr hands it
# to libgit2 only there, only when neither the user's environment nor git names
# a store of its own, and a failure to do so never ends karr. The library call
# is stood in for; that HTTPS then works is measured with a built binary.

my @ENV_NAMES = qw( SSL_CERT_FILE SSL_CERT_DIR GIT_SSL_CAINFO GIT_SSL_CAPATH );
delete @ENV{@ENV_NAMES};

my $dir = tempdir( CLEANUP => 1 );
open my $fh, '>', "$dir/karr-cacert.pem" or die $!;
close $fh;

sub set_bundle {
  my (%arg) = @_;
  my @calls;
  local @ENV{@ENV_NAMES};
  delete @ENV{@ENV_NAMES};
  $ENV{$_} = $arg{env}{$_} for keys %{ $arg{env} || {} };
  local @INC = ( @INC, $arg{bundle} // 1 ? $dir : () );
  no warnings qw( redefine once );
  local *App::karr::Git::_run_git = sub {
    return { failure => $arg{no_git} ? 'start' : '', status => $arg{config} ? 0 : 1 << 8 };
  };
  local *Git::Libgit2::FFI::git_libgit2_opts_str_str = sub {
    push @calls, [@_];
    die "no such option\n" if $arg{die};
    return $arg{rc} // 0;
  };
  local *Git::Libgit2::GIT_OPT_SET_SSL_CERT_LOCATIONS = sub () { 12 };
  local $^O = $arg{os} // 'MSWin32';
  my $lived = eval { App::karr::Git->new( dir => '.' )->_set_ca_bundle; 1 };
  return ( $lived, \@calls );
}

sub calls { return ( set_bundle(@_) )[1] }

for my $os (qw( MSWin32 darwin )) {
  is_deeply calls( os => $os ), [ [ 12, "$dir/karr-cacert.pem", undef ] ], "$os: the bundle is set";
}
is_deeply calls( os => 'linux' ), [], 'Linux is left alone';
is_deeply calls( bundle => 0 ), [], 'no bundle packed, nothing set';

for my $name (@ENV_NAMES) {
  is_deeply calls( env => { $name => 'x' } ), [], "$name is the user's choice";
}
is_deeply calls( config => 1 ), [], 'a store in git config is the user\'s choice';
is scalar @{ calls( no_git => 1 ) }, 1, 'without git nothing is configured for it';

ok( ( set_bundle( rc => -1 ) )[0], 'a refused bundle does not end karr' );
ok( ( set_bundle( die => 1 ) )[0], 'nor does a library without the call' );

# What counts as a store in git's config, asked of the real git.
{
  local $ENV{GIT_CONFIG_NOSYSTEM} = 1;
  local $ENV{GIT_CONFIG_GLOBAL}   = "$dir/no-global";
  local $ENV{HOME}                = $dir;
  local $ENV{XDG_CONFIG_HOME}     = $dir;

  for my $case (
    [ 'http.sslVerify',                           0 ],
    [ 'http.sslCAInfo',                           1 ],
    [ 'http.sslCAPath',                           1 ],
    [ 'http.https://git.example.com/.sslCAInfo',  1 ],
    )
  {
    my ( $key, $named ) = @$case;
    my $repo = tempdir( CLEANUP => 1 );
    system( 'git', 'init', '-q', $repo ) == 0 or die 'git init failed';
    system( 'git', '-C', $repo, 'config', $key, 'x' ) == 0 or die 'git config failed';
    is( App::karr::Git->new( dir => $repo )->_git_names_ca_store, $named, "$key => $named" );
  }
}

done_testing;
