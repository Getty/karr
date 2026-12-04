package TestGit;
use strict;
use warnings;
use Test::More;
use Exporter 'import';
use TestEnv; # k288: scrub KARR_CLAIM before any test using this helper runs

our @EXPORT_OK = qw( require_git_c git_at_least require_git_worktree );

# Call at the top of a test file (before use_ok / subtests).
# Emits plan skip_all and exits if git < 1.8.5 (no -C support).
sub require_git_c {
    my $raw = `git --version 2>/dev/null` || '';
    my ($maj, $min, $pat) = $raw =~ /(\d+)\.(\d+)\.(\d+)/;
    ($maj, $min, $pat) = (0, 0, 0) unless defined $maj;
    unless ($maj > 1 || ($maj == 1 && $min > 8)
         || ($maj == 1 && $min == 8 && $pat >= 5)) {
        plan skip_all => "git $maj.$min.$pat too old (need >= 1.8.5 for -C flag)";
    }
}

# True when the git on PATH is at least MAJOR.MINOR (k355: the oldest git karr
# works with is 1.8.5, what a test needs beyond that it states and skips for).
sub git_at_least {
    my ($want_maj, $want_min) = @_;
    my $raw = `git --version 2>/dev/null` || q{};
    my ($maj, $min) = $raw =~ /(\d+)\.(\d+)/ or return 0;
    return $maj > $want_maj || ($maj == $want_maj && $min >= $want_min) ? 1 : 0;
}

# git worktree arrived in git 2.5. Call at the top of a file about worktrees.
sub require_git_worktree {
    return if git_at_least( 2, 5 );
    my $raw = `git --version 2>/dev/null` || q{git ?};
    chomp $raw;
    plan skip_all => "$raw has no worktrees (git worktree needs git 2.5)";
}

1;
