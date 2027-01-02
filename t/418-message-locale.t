#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
# The stand-in git is a script found through a POSIX PATH (as in t/74).
BEGIN { plan skip_all => 'needs a POSIX shell for the stand-in git' if $^O eq 'MSWin32' }
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();
use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use POSIX ();
use TestDenied qw( new_scene run_subproc allow pushes reset_log karr_config can_deny no_atomic );
use TestClosures qw( require_native_transport );
use App::karr::Git;

# Ticket k418: the class of a failed push is read from what git and libgit2
# say, and both said it in the caller's language. git translates its messages
# (gettext) and libgit2 ends an OS error with strerror(errno); with
# LC_ALL=de_DE.UTF-8 a remote this user cannot write was "stale" on the CLI
# route (create ran three times) and "rejected" on the native one, and a server
# without atomic pushes could not be pushed to at all, because its answer
# ("the receiving end does not support --atomic push") was not recognised.
#
# Two halves:
#
#   * what karr hands a git child and what it does to its own process, which
#     needs no translation on the machine: a stand-in git records the locale
#     variables it is started with;
#   * the scenes themselves in a real bin/karr process under de_DE.UTF-8,
#     where that locale and the translations are installed, against the same
#     scene under C.

# ---------------------------------------------------------------------------
# The git child's environment
# ---------------------------------------------------------------------------

my @LOCALE_VARS = qw( LC_ALL LC_MESSAGES LANGUAGE LANG );

# An executable `git` that appends the locale variables it sees to $record.
sub recording_git {
    my $bin    = tempdir( CLEANUP => 1 );
    my $record = path( $bin, 'seen' );
    my $exe    = path( $bin, 'git' );
    $exe->spew_utf8( "#!$^X\nuse strict;\nuse warnings;\n" . <<'FAKE' );
open my $fh, '>>', $ENV{KARR_T418_RECORD} or die "record: $!";
print {$fh} join( "\t", map { $_ . '=' . ( $ENV{$_} // '<unset>' ) } qw( LC_ALL LC_MESSAGES LANGUAGE LANG ) ), "\n";
close $fh or die "record: $!";
exit 0;
FAKE
    chmod 0755, "$exe" or die "chmod: $!";
    return ( $bin, $record );
}

# The last call the stand-in recorded, as a hash.
sub seen {
    my ($record) = @_;
    my @lines = $record->exists ? $record->lines_utf8( { chomp => 1 } ) : ();
    return undef unless @lines;
    return { map { split /=/, $_, 2 } split /\t/, $lines[-1] };
}

# The locale a program takes its messages from (POSIX: LC_ALL, then the
# category's own variable, then LANG).
sub message_locale {
    my ($env) = @_;
    for my $var (qw( LC_ALL LC_MESSAGES LANG )) {
        my $value = $env->{$var};
        return $value if defined $value && $value ne '<unset>' && length $value;
    }
    return 'C';
}

my $scene = new_scene();
my $git   = App::karr::Git->new( dir => $scene->{clone} );

for my $case (
    [ 'a German LC_ALL and LANGUAGE', { LC_ALL => 'de_DE.UTF-8', LANGUAGE => 'de', LANG => 'de_DE.UTF-8' } ],
    [ 'LC_MESSAGES and LANGUAGE alone', { LC_MESSAGES => 'de_DE.UTF-8', LANGUAGE => 'de:fr' } ],
    [ 'only LANG',                      { LANG => 'de_DE.UTF-8' } ],
    [ 'no locale variable at all',      {} ],
) {
    my ( $name, $caller ) = @$case;
    subtest "the git child's message locale is C, called with $name" => sub {
        my ( $bin, $record ) = recording_git();
        local %ENV = %ENV;
        delete @ENV{@LOCALE_VARS};
        $ENV{$_} = $caller->{$_} for keys %$caller;
        $ENV{PATH}             = "$bin:$ENV{PATH}";
        $ENV{KARR_T418_RECORD} = "$record";
        my %before = map { $_ => $ENV{$_} } @LOCALE_VARS;

        my $run = $git->_run_git('version');
        ok $run->{ok}, 'the stand-in git ran' or diag explain $run;
        my $got = seen($record);
        ok $got, 'and recorded its environment' or return;
        is message_locale($got), 'C', 'its messages come in the C locale'
            or diag explain $got;
        # GNU gettext prefers LANGUAGE to the locale for every locale but the
        # one named exactly "C"; a child that gets none depends on no such rule.
        is $got->{LANGUAGE}, '<unset>', 'and no LANGUAGE reaches it';

        $record->remove;
        $git->_cli_transport( 'fetch', 'origin', ['+refs/karr/*:refs/karr-local/t418/*'] );
        $got = seen($record);
        ok $got, 'a transport verb starts the stand-in too' or return;
        is message_locale($got), 'C', 'with the same message locale' or diag explain $got;
        is $got->{LANGUAGE}, '<unset>', 'and no LANGUAGE';

        is_deeply { map { $_ => $ENV{$_} } @LOCALE_VARS }, \%before,
            "karr's own environment is as the caller set it: the pin is the child's";
    };
}

# ---------------------------------------------------------------------------
# karr's own process: libgit2's strerror text
# ---------------------------------------------------------------------------

subtest 'opening a repository takes the process out of a translated message locale' => sub {
    my $category = eval { POSIX::LC_MESSAGES() };
    plan skip_all => 'this platform has no LC_MESSAGES' unless defined $category;

    my $was = POSIX::setlocale($category);
    my ($foreign) = grep {
        my $took = POSIX::setlocale( $category, $_ );
        defined $took && $took !~ /\A(?:C|POSIX)\z/;
    } qw( de_DE.UTF-8 C.UTF-8 en_US.UTF-8 );
    unless ( defined $foreign ) {
        POSIX::setlocale( $category, $was ) if defined $was;
        plan skip_all => 'no locale other than C installed (tried de_DE.UTF-8, C.UTF-8, en_US.UTF-8)';
    }
    isnt POSIX::setlocale($category), 'C', "the process reports in $foreign (precondition)";

    ok( App::karr::Git->new( dir => $scene->{clone} )->is_repo, 'the repository opens' );
    is POSIX::setlocale($category), 'C',
        'and LC_MESSAGES is C from then on: what libgit2 appends to an OS error is English';
    POSIX::setlocale( $category, $was ) if defined $was;
};

# ---------------------------------------------------------------------------
# The scenes, in a real process under de_DE.UTF-8
# ---------------------------------------------------------------------------

my %LOCALE = (
    C  => { LC_ALL => 'C' },
    de => { LC_ALL => 'de_DE.UTF-8', LANGUAGE => 'de' },
);

# Run $code with the locale variables of $name and nothing else of the kind.
sub under_locale {
    my ( $name, $code ) = @_;
    local %ENV = %ENV;
    delete @ENV{ @LOCALE_VARS, grep { /\ALC_/ } keys %ENV };
    $ENV{$_} = $LOCALE{$name}{$_} for keys %{ $LOCALE{$name} };
    return $code->();
}

# Whether git answers in German there, and whether the C library does: two
# different sets of translations, and the native route needs only the second.
my $GIT_TRANSLATED = do {
    my %said = map {
        my $name = $_;
        ( $name => under_locale( $name, sub { scalar `git --no-such-option 2>&1` } ) );
    } keys %LOCALE;
    length $said{C} && $said{C} ne $said{de} ? 1 : 0;
};
my $LIBC_TRANSLATED = do {
    my %said = map {
        my $name = $_;
        ( $name => under_locale( $name, sub {
            delete local $ENV{PERL5OPT};    # a bare perl, without the test guard
            scalar `"$^X" -MPOSIX -e "print POSIX::strerror(13)"`;
        } ) );
    } keys %LOCALE;
    length $said{C} && $said{C} ne $said{de} ? 1 : 0;
};
note 'git translated under de_DE.UTF-8: ' . ( $GIT_TRANSLATED ? 'yes' : 'no' )
    . ', C library translated: ' . ( $LIBC_TRANSLATED ? 'yes' : 'no' );

# A scene's run, reduced to what must not depend on the language: the exit
# code, both streams with the scene's own paths and times taken out, the
# number of `git push` runs, the clone's read-only state and whether the card
# reached the origin.
sub outcome {
    my ( $locale, $prepare, %opt ) = @_;
    my $s = new_scene( seed => 1 );
    $prepare->($s);
    reset_log($s);
    my $r = under_locale( $locale, sub {
        local $ENV{KARR_NO_CLI_FALLBACK} = $opt{native} ? 1 : 0;
        run_subproc( $s, 'create', 'probe' );
    } );
    my $pushes = pushes($s);
    my $config = karr_config($s);
    allow($s);
    diag "[$locale] exit $r->{exit}\nstdout: $r->{stdout}\nstderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    my %text;
    for my $stream (qw( stdout stderr )) {
        ( my $text = $r->{$stream} ) =~ s/\Q$s->{work}\E/<scene>/g;
        $text =~ s/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ/<time>/g;
        $text{$stream} = $text;
    }
    my $card = `git -C '$s->{origin}' for-each-ref --format='%(refname)' refs/karr/tasks/2`;
    return {
        exit     => $r->{exit},
        %text,
        pushes   => $pushes,
        readonly => $config->{'karr.readonly'} // '',
        on_origin => length $card ? 1 : 0,
    };
}

my $DENIED = qr/^karr: write access to the remote 'origin' \(.*\) was denied: /m;

for my $case (
    [ 'CLI',    0, $GIT_TRANSLATED,  'git has no German translation here (LC_ALL=de_DE.UTF-8 git --no-such-option answers as under C)' ],
    [ 'native', 1, $LIBC_TRANSLATED, 'the de_DE.UTF-8 locale is not installed (strerror answers as under C)' ],
) {
    my ( $route, $native, $translated, $why_not ) = @$case;
    subtest "$route route, remote refs/ unwritable: denied under de_DE.UTF-8 as under C" => sub {
        plan skip_all => 'running as root: the bare repository cannot be made read-only' unless can_deny();
        plan skip_all => $why_not unless $translated;
        require_native_transport() if $native;

        my $lock_refs = sub { system( 'chmod', '-R', 'a-w', "$_[0]{origin}/refs" ) == 0 or die 'chmod' };
        my $c  = outcome( C  => $lock_refs, native => $native );
        my $de = outcome( de => $lock_refs, native => $native );

        is $c->{exit}, 1, 'under C: exit 1';
        like $c->{stderr}, $DENIED, 'under C: the denial message (precondition)';
        is $c->{readonly}, 'denied', 'under C: the clone is read-only from then on';

        is $de->{exit}, $c->{exit}, 'under de_DE.UTF-8: the same exit code';
        like $de->{stderr}, $DENIED, 'the denial message';
        unlike $de->{stderr}, qr/Push retry|Push failed after|pulling that in first|changed on the remote/,
            'no retry and not the stale path';
        is $de->{readonly}, $c->{readonly}, 'the same read-only state';
        is $de->{pushes}, $c->{pushes}, 'the same number of git push runs' unless $native;
        is $de->{on_origin}, 0, 'and no card on the origin';
        is $de->{stderr}, $c->{stderr}, 'stderr is the same text in either locale';
        is $de->{stdout}, $c->{stdout}, 'and so is stdout';
    };
}

subtest 'CLI route, a server without atomic pushes: the card lands under de_DE.UTF-8 as under C' => sub {
    plan skip_all => 'git has no German translation here (LC_ALL=de_DE.UTF-8 git --no-such-option answers as under C)'
        unless $GIT_TRANSLATED;

    my $c  = outcome( C  => \&no_atomic );
    my $de = outcome( de => \&no_atomic );

    is $c->{exit}, 0, 'under C: exit 0';
    like $c->{stdout}, qr/^Created task 2\b/m, 'under C: the card is announced (precondition)';
    is $c->{on_origin}, 1, 'under C: and is on the origin';

    is $de->{exit}, $c->{exit}, 'under de_DE.UTF-8: the same exit code';
    is $de->{on_origin}, 1, 'the card is on the origin';
    unlike $de->{stderr}, qr/Push failed after/, 'no "Push failed after 3 attempts"';
    is $de->{pushes}, $c->{pushes}, 'the same number of git push runs: once with --atomic, once without';
    is $de->{stdout}, $c->{stdout}, 'stdout is the same text in either locale';
    is $de->{stderr}, $c->{stderr}, 'and so is stderr';
};

done_testing;
