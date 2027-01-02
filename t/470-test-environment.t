#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;

# k470: a test run must not depend on the developer's environment or git
# configuration: KARR_ROLE (exported to agents by karr-foundation), a proxy,
# NO_COLOR, a ~/.gitconfig with core.hooksPath or commit.gpgsign. The test
# helpers clear the ambient variables and give git no global or system config.
# The one value they inject themselves keeps git from guessing an identity
# (k416).
#
# Each scene is a child perl started with a hostile environment, which loads a
# helper the way a test file does and reports what it then sees. This file
# loads no helper itself, and works in tempdirs only.
BEGIN {
    # Not the repository a git hook was running in (k471).
    delete @ENV{qw(
        GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
        GIT_OBJECT_DIRECTORY
    )};
}

use Cwd qw( abs_path );
use JSON::MaybeXS ();
use Path::Tiny qw( path );

my $ROOT = abs_path('.');

# Git before 2.31 does not read GIT_CONFIG_COUNT.
my ( $major, $minor ) = ( `git --version` // '' ) =~ /(\d+)\.(\d+)/;
my $INJECTS = ( $major // 0 ) > 2 || ( ( $major // 0 ) == 2 && $minor >= 31 );

my @AMBIENT = qw(
    KARR_CLAIM KARR_ROLE KARR_REPO KARR_TASK KARR_NO_CLI_FALLBACK
    KARR_TRANSPORT_TIMEOUT KARR_NO_AUTO_FETCH
    http_proxy https_proxy all_proxy no_proxy
    HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY
    NO_COLOR ANSI_COLORS_DISABLED COLUMNS
    GIT_SSH GIT_SSH_COMMAND GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM
    GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS
    GIT_NAMESPACE XDG_CONFIG_HOME
    GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL
);

# The suite's own switches, which choose how it runs and have to survive.
my @SWITCHES = qw( KARR_TEST_SUBPROC KARR_TEST_CLOSURES KARR_TEST_RACE );

# A home directory whose git config would change what tests do.
my $hostile = Path::Tiny->tempdir;
my $hooks   = $hostile->child('hooks');
$hooks->mkpath;
my $config = <<"INI";
[user]
\tname = Hostile Developer
\temail = hostile\@karr.test
[core]
\thooksPath = $hooks
[init]
\tdefaultBranch = trunk
[commit]
\tgpgsign = true
INI
$hostile->child('.gitconfig')->spew($config);
$hostile->child('xdg', 'git')->mkpath;
$hostile->child('xdg', 'git', 'config')->spew("[karrtest]\n\txdg = yes\n");
$hostile->child('elsewhere')->spew("[karrtest]\n\tfile = yes\n");

my $CHILD = <<'PERL';
use strict;
use warnings;
BEGIN {
    my $helper = shift @ARGV;
    ( my $file = "$helper.pm" ) =~ s{::}{/}g;
    require $file;
}
use JSON::MaybeXS ();
use App::karr::Git;

my ( $repo, $out ) = @ARGV;
sub run {
    open my $fh, '-|', 'git', '-C', $repo, @_ or die "git: $!";
    my $text = do { local $/; <$fh> } // '';
    close $fh;
    return $? ? undef : $text;
}
system( 'git', 'init', '-q', $repo ) == 0 or die 'git init failed';
my %seen = (
    env     => {%ENV},
    list    => run(qw( config --list )),
    origins => run(qw( config --show-origin --list )),
    head    => run(qw( symbolic-ref HEAD )),
);
# What libgit2, which karr reads through, sees in the same process.
my $git = App::karr::Git->new( dir => $repo );
$seen{libgit2}{$_} = $git->_config_string($_)
    for qw( user.name user.email core.hookspath init.defaultbranch
            commit.gpgsign filter.lfs.clean karrtest.xdg );

# And in a karr child of this process.
my $code = q{use App::karr::Git; my $g = App::karr::Git->new( dir => shift );}
  . q{print join '|', map { $g->_config_string($_) // '' }}
  . q{ qw( user.name core.hookspath filter.lfs.clean );};
open my $fh, '-|', $^X, '-e', $code, $repo or die "perl: $!";
$seen{grandchild} = do { local $/; <$fh> };
close $fh;

open my $json, '>:raw', $out or die "write $out: $!";
print {$json} JSON::MaybeXS->new( utf8 => 1 )->encode( \%seen );
close $json;
PERL

sub report_of {
    my ($helper) = @_;
    my $work = Path::Tiny->tempdir;
    $work->child('child.pl')->spew($CHILD);
    {
        local %ENV = %ENV;
        delete $ENV{KARR_TEST_HOME};
        $ENV{$_} = "hostile-$_" for @AMBIENT;
        $ENV{$_} = "kept-$_"    for @SWITCHES;
        delete $ENV{KARR_TEST_SUBPROC};    # TestKarr reads it at load time
        # What would keep the child or its git from running at all stays valid.
        $ENV{GIT_CONFIG_COUNT}      = 1;
        $ENV{GIT_CONFIG_KEY_0}      = 'karrtest.count';
        $ENV{GIT_CONFIG_VALUE_0}    = 'yes';
        $ENV{GIT_CONFIG_PARAMETERS} = q{'karrtest.parameters=yes'};
        $ENV{GIT_CONFIG}            = $hostile->child('elsewhere')->stringify;
        $ENV{GIT_CONFIG_GLOBAL}     = $hostile->child('.gitconfig')->stringify;
        $ENV{GIT_CONFIG_SYSTEM}     = $hostile->child('.gitconfig')->stringify;
        $ENV{XDG_CONFIG_HOME}       = $hostile->child('xdg')->stringify;
        $ENV{HOME} = $ENV{USERPROFILE} = $hostile->stringify;

        system( $^X, "-I$ROOT/lib", "-I$ROOT/t/lib",
            $work->child('child.pl')->stringify, $helper,
            $work->child('repo')->stringify,
            $work->child('report')->stringify ) == 0
            or return;
    }
    return JSON::MaybeXS->new( utf8 => 1 )
        ->decode( $work->child('report')->slurp_raw );
}

for my $helper (qw( TestEnv TestGit TestKarr )) {
    subtest "loading $helper" => sub {
        my $seen = report_of($helper);
        ok( $seen, 'the child ran' ) or return;

        my $env = $seen->{env};
        # Allowed only with the value TestEnv itself sets.
        my %own = (
            GIT_CONFIG_NOSYSTEM => 1,
            GIT_CONFIG_COUNT    => 1,
            GIT_CONFIG_KEY_0    => 'user.useConfigOnly',
            GIT_CONFIG_VALUE_0  => 'true',
        );
        is_deeply(
            [ grep { exists $env->{$_} && $env->{$_} ne ( $own{$_} // '' ) } @AMBIENT ],
            [], 'no ambient variable is left' );
        is( $env->{GIT_CONFIG_NOSYSTEM}, 1, 'git reads no system config' );
        isnt( $env->{HOME}, $hostile->stringify, 'HOME is not the developer\'s' );
        is( $env->{$_}, "kept-$_", "$_ survives" )
            for grep { $_ ne 'KARR_TEST_SUBPROC' } @SWITCHES;

        ok( defined $seen->{list}, 'git config --list works' );
        unlike(
            $seen->{list} // '',
            qr/hostile|hookspath|defaultbranch|gpgsign|filter\.lfs|karrtest/i,
            'git sees no global, system or injected value' );
      SKIP: {
            skip 'git without --show-origin', 1 unless defined $seen->{origins};
            is_deeply(
                [ grep { !m{\Afile:\.git/config\t}
                        && $_ ne "command line:\tuser.useconfigonly=true" }
                        split /\n/, $seen->{origins} ],
                [], 'every value git sees is the repository\'s own' );
        }
      SKIP: {
            skip 'git before 2.31 takes no config from the environment', 1
                unless $INJECTS;
            like( $seen->{list} // '', qr/^user\.useconfigonly=true$/m,
                'git may not guess an identity' );
        }
        unlike( $seen->{head} // '', qr/trunk/, 'init.defaultBranch is not applied' );

        is_deeply(
            [ grep { length( $seen->{libgit2}{$_} // '' ) }
                    sort keys %{ $seen->{libgit2} } ],
            [], 'libgit2 sees no global or system value either' );
        is( $seen->{grandchild}, '||', 'nor does a perl the test starts' );
    };
}

done_testing;
