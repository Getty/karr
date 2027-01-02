package TestEnv;
use strict;
use warnings;

# k288: a test process must not inherit the developer's own KARR_CLAIM --
# every command that takes --claim defaults to it (ADR 0005), the skill has
# every agent export it first thing, and a suite that only passes under an
# unset KARR_CLAIM fails for exactly the people it tells to set one. Deleting
# it here, at load time, covers both a dispatched in-process command object
# and a spawned bin/karr child, since both read it from this same %ENV. A
# test that wants KARR_CLAIM sets it itself, after loading this module
# (typically `local $ENV{KARR_CLAIM} = '...'` inside one subtest).
delete $ENV{KARR_CLAIM};

# k471: nor the repository a git hook or `git rebase --exec` was running in.
# These override `git -C DIR`, so a test would set its identity and refs in
# that repository. At load time for the same reason as above, in a BEGIN so
# that they are gone before any module below is loaded.
BEGIN {
    delete @ENV{qw(
        GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
        GIT_OBJECT_DIRECTORY
    )};
}

# k470: nor the rest of what the developer's shell has set and karr or git
# reads -- KARR_ROLE (karr-foundation exports it to agents), a proxy that the
# loopback stand-ins would be reached through, colour and width, the ssh
# command, injected git config, an identity for git (k416). The suite's own switches, KARR_TEST_*, are how
# a run is deliberately changed and stay. As above, this happens at load time
# only: a test sets what it wants after loading the helper.
BEGIN {
    delete @ENV{qw(
        KARR_ROLE KARR_REPO KARR_TASK KARR_NO_CLI_FALLBACK
        KARR_TRANSPORT_TIMEOUT KARR_NO_AUTO_FETCH
        NO_COLOR ANSI_COLORS_DISABLED COLUMNS
        GIT_SSH GIT_SSH_COMMAND GIT_NAMESPACE XDG_CONFIG_HOME
        GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME
        GIT_COMMITTER_EMAIL EMAIL
    )};
    delete @ENV{ grep { /\A(?:https?|all|no)_proxy\z/i || /\AGIT_CONFIG(?:_|\z)/ }
        keys %ENV };
}

# k470: and no global or system git config, which could make a setup command of
# a test sign its commits, run the developer's hooks or name its branches
# otherwise. GIT_CONFIG_GLOBAL only exists from git 2.32 and karr supports git
# 2.4, so the global files are left behind with HOME: an empty directory for
# the whole run. GIT_CONFIG_NOSYSTEM takes care of /etc/gitconfig for git, and
# TestSandbox does the same for libgit2. Before anything loads libgit2, which
# reads HOME once. KARR_TEST_HOME tells a helper loaded in a child process that
# this is done, so that the HOME a test gave that child stays.
BEGIN {
    $ENV{GIT_CONFIG_NOSYSTEM} = 1;
    unless ( $ENV{KARR_TEST_HOME} ) {
        require File::Temp;
        $ENV{KARR_TEST_HOME} =
            File::Temp::tempdir( 'karr-home-XXXXXXXX', TMPDIR => 1, CLEANUP => 1 );
        $ENV{HOME}        = $ENV{KARR_TEST_HOME};
        $ENV{USERPROFILE} = $ENV{KARR_TEST_HOME} if $^O eq 'MSWin32';
    }
}

# k416: and git may not guess an identity from the host name. A setup command
# that commits without one passes on a developer machine and fails on a smoker
# or in a container, so it fails everywhere. Injected through the environment
# and not through the scratch HOME, because scenes move HOME (TestDenied).
# Git before 2.31 ignores these variables.
BEGIN {
    $ENV{GIT_CONFIG_COUNT}   = 1;
    $ENV{GIT_CONFIG_KEY_0}   = 'user.useConfigOnly';
    $ENV{GIT_CONFIG_VALUE_0} = 'true';
}

# k328: on MSWin32 the sh-style setup commands of the test files go to Git's
# sh instead of cmd.exe. A no-op everywhere else.
use TestShell;

# k370: every test that loads this helper (TestGit and TestKarr do) also loads
# the sandbox guard, in this process and, through PERL5OPT and PERL5LIB, in
# every perl it starts: no karr run of a test may open the repository the test
# run started in, however it is started. @INC is made absolute first, as
# TestKarr does (k336), so loading App::karr::Git here cannot pin a relative
# `lib` that a later chdir would resolve against another repository.
BEGIN {
    require File::Spec;
    @INC = map {
        ref $_ || File::Spec->file_name_is_absolute($_) ? $_ : File::Spec->rel2abs($_)
    } @INC;
}
use TestSandbox;

1;
