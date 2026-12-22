#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use File::Temp qw( tempdir );

use App::karr::Git;

# The Windows binaries carry a CA bundle as karr-cacert.pem on @INC (k363),
# since their libgit2 finds no CA store for HTTPS. karr hands it to libgit2
# only on Windows, only when the user names no store of their own, and a
# failure to do so never ends karr. The library call is stood in for; that
# HTTPS then works was measured on Windows.

my $dir = tempdir( CLEANUP => 1 );
open my $fh, '>', "$dir/karr-cacert.pem" or die $!;
close $fh;

sub set_bundle {
  my (%arg) = @_;
  my @calls;
  local $ENV{SSL_CERT_FILE};
  local $ENV{SSL_CERT_DIR};
  delete @ENV{qw( SSL_CERT_FILE SSL_CERT_DIR )};
  %ENV = ( %ENV, %{ $arg{env} || {} } );
  local @INC = ( @INC, $arg{bundle} ? $dir : () );
  no warnings qw( redefine once );
  local *Git::Libgit2::FFI::git_libgit2_opts_str_str = sub {
    push @calls, [@_];
    die "no such option\n" if $arg{die};
    return $arg{rc} // 0;
  };
  local *Git::Libgit2::GIT_OPT_SET_SSL_CERT_LOCATIONS = sub () { 12 };
  local $^O = $arg{os} // 'MSWin32';
  my $lived = eval { App::karr::Git::_set_ca_bundle(); 1 };
  return ( $lived, \@calls );
}

{
  my ( $lived, $calls ) = set_bundle( bundle => 1 );
  ok $lived;
  is_deeply $calls, [ [ 12, "$dir/karr-cacert.pem", undef ] ], 'Windows: the bundle is set';
}

is_deeply [ set_bundle( bundle => 1, os => 'linux' ) ]->[1], [], 'other systems are left alone';
is_deeply [ set_bundle( bundle => 0 ) ]->[1], [], 'no bundle, nothing set';
is_deeply [ set_bundle( bundle => 1, env => { SSL_CERT_FILE => 'x' } ) ]->[1], [],
  'SSL_CERT_FILE is the user\'s choice';
is_deeply [ set_bundle( bundle => 1, env => { SSL_CERT_DIR => 'x' } ) ]->[1], [],
  'SSL_CERT_DIR is the user\'s choice';

ok [ set_bundle( bundle => 1, rc => -1 ) ]->[0], 'a refused bundle does not end karr';
ok [ set_bundle( bundle => 1, die => 1 ) ]->[0], 'nor does a library without the call';

done_testing;
