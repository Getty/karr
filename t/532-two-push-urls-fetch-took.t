#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr qw( run_karr );
require_git_c();

use File::Temp qw( tempdir );
use Path::Tiny qw( path );
use App::karr::Git;

# Ticket k532, a regression of k526. A remote with two push URLs on servers
# that take no atomic push: git sends the refs to each URL in turn and each
# writes what it can. The first URL is the repository this clone fetches
# from.
#
#   To /srv/one.git
#   *  <oid>:refs/karr/tasks/2/data   [new reference]
#   To /srv/two.git
#   !  <oid>:refs/karr/tasks/2/data   [rejected] (stale info)
#
# Since k526 a ref counts as landed only when every push URL took it, and
# that one fact served two questions. For the mirror it is the right one: a
# pull reads the fetch URL alone, and the next push has to send the ref to
# the other URL again. For what a failed push does with the command's own
# writes it is the wrong one. The card above is on the repository every clone
# fetches from, and:
#
#  - karr create took it back as stale, pulled -- which brought its own card
#    back as the remote's -- and ran again on top of that: the card stood
#    twice on the fetch repository, exit 0;
#  - karr edit took its note back, pulled it in again and said "Nothing this
#    command wrote was published ... Run the command again", and whoever did
#    wrote the note twice.
#
# So there are two facts. A ref goes into the mirror when every push URL took
# it (k526, t/526-two-push-urls.t, unchanged). A ref of the command is
# published when the fetch URL took it: that is what the next pull reads, so
# after a stale push it is not taken back and the command does not run again.
# What another push URL wrote says nothing about the fetch repository, and is
# neither. A push that failed for another reason takes nothing back and is
# reported by the mirror, as before.
#
# The scenes are the hub reviewer's two recipes, rebuilt. Throwaway
# repositories only.

my $CARD     = 'refs/karr/tasks/2/data';
my $MIRRORED = 'refs/karr-remote/origin/tasks/2/data';
my $COUNTER  = 'refs/karr/meta/next-id';

sub _rev {
    my ( $dir, $ref ) = @_;
    my $oid = `git -C '$dir' rev-parse -q --verify '$ref' 2>/dev/null`;
    return $oid =~ /\A([0-9a-f]{40})/ ? $1 : '';
}

sub _data {
    my ( $dir, $ref ) = @_;
    my $text = `git -C '$dir' show '$ref:data' 2>/dev/null`;
    return defined $text ? $text : '';
}

sub _said {
    my ($r) = @_;
    return "stdout: $r->{stdout}\nstderr: $r->{stderr}";
}

# { id => title } of the cards a repository holds.
sub _titles {
    my ($dir) = @_;
    my %title;
    for my $ref ( split /\n/, `git -C '$dir' for-each-ref --format='%(refname)' refs/karr/tasks` ) {
        next unless $ref =~ m{\Arefs/karr/tasks/([0-9]+)/data\z};
        my $id = $1;
        $title{$id} = _data( $dir, $ref ) =~ /^title:\s*(.*)$/m ? $1 : '';
    }
    return \%title;
}

sub _refuse {
    my ($repo) = @_;
    path("$repo/hooks/pre-receive")->spew_raw(<<'HOOK');
#!/bin/sh
echo "k532: this repository takes nothing" >&2
exit 1
HOOK
    chmod 0755, "$repo/hooks/pre-receive" or die "chmod pre-receive: $!";
    return;
}

sub _take_again {
    my ($repo) = @_;
    unlink "$repo/hooks/pre-receive" or die "unlink pre-receive: $!";
    return;
}

# Whether a pre-receive hook of a repository under the temp directory runs and
# refuses: asked of plain git, never of karr (t/526).
sub _hook_refuses {
    my $work = tempdir( 'k532-probe-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    my ( $o, $c ) = ( "$work/o.git", "$work/c" );
    system( 'git', 'init', '-q', '--bare', $o ) == 0 or return 0;
    system( 'git', 'init', '-q', $c ) == 0 or return 0;
    _refuse($o);
    my $tree = `git -C '$c' hash-object -w -t tree /dev/null`;
    chomp $tree;
    my $oid = `git -C '$c' -c user.name=p -c user.email=p\@karr.test commit-tree $tree -m probe`;
    chomp $oid;
    return 0 unless $oid =~ /\A[0-9a-f]{40}\z/;
    my $out = `git -C '$c' push --porcelain '$o' $oid:refs/karr/probe 2>/dev/null`;
    return 0 unless $? >> 8;
    return 0 unless $out =~ /^!\t[^\t]*\t.*pre-receive hook declined/m;
    return _rev( $o, 'refs/karr/probe' ) eq '' ? 1 : 0;
}

sub _identity {
    my ($dir) = @_;
    system( 'git', '-C', $dir, 'config', 'user.email', 'dev@karr.test' ) == 0 or die;
    system( 'git', '-C', $dir, 'config', 'user.name',  'Dev' ) == 0 or die;
    return;
}

# one.git and two.git with the same published board -- a seed card, number 1
# -- and the clone a/, which fetches from one.git and pushes to both, one.git
# first. Neither server takes an atomic push unless atomic => 1.
sub _scene {
    my (%opt) = @_;
    my $work = tempdir( 'k532-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    my %s = ( work => $work, one => "$work/one.git", two => "$work/two.git", a => "$work/a" );
    for my $bare ( @s{qw( one two )} ) {
        system( 'git', 'init', '-q', '--bare', $bare ) == 0 or die "cannot create $bare";
        next if $opt{atomic};
        system( 'git', '-C', $bare, 'config', 'receive.advertiseAtomic', 'false' ) == 0
            or die 'git config receive.advertiseAtomic';
    }
    system("git clone -q '$s{one}' '$s{a}' 2>/dev/null") == 0 or die 'cannot clone';
    _identity( $s{a} );
    for my $url ( @s{qw( one two )} ) {
        system( 'git', '-C', $s{a}, 'config', '--add', 'remote.origin.pushurl', $url ) == 0
            or die "cannot add the push URL $url";
    }
    for my $setup (
        [ 'init',   '--name', 'K532' ],
        [ 'create', 'seed', '--status', 'todo' ],
        ['sync'],
    ) {
        my $r = run_karr( '.', '--dir', $s{a}, @$setup );
        die "setup 'karr @$setup' failed: $r->{stdout}$r->{stderr}" if $r->{exit};
    }
    for my $bare ( @s{qw( one two )} ) {
        die "setup: the board did not reach $bare" if _rev( $bare, 'refs/karr/tasks/1/data' ) eq '';
    }
    return \%s;
}

# One of the two repositories ($which: 'one' or 'two') goes its own way: a
# clone of it alone creates a card there, which takes number 2 and moves the
# id counter on that repository and nowhere else.
sub _moves_on {
    my ( $s, $which ) = @_;
    my $other = $which eq 'one' ? 'two' : 'one';
    my $b = "$s->{work}/b";
    system("git clone -q '$s->{$which}' '$b' 2>/dev/null") == 0 or die "cannot clone $which.git";
    _identity($b);
    for my $step ( ['sync'], [ 'create', 'foreign', '--status', 'todo' ] ) {
        my $r = run_karr( '.', '--dir', $b, @$step );
        die "setup 'karr @$step' in b failed: $r->{stdout}$r->{stderr}" if $r->{exit};
    }
    die "setup: $which.git has no card 2 of its own"
        unless ( _titles( $s->{$which} )->{2} // '' ) eq 'foreign';
    die "setup: $other.git has a card 2" if exists _titles( $s->{$other} )->{2};
    return;
}

# two.git misses one write: it refuses while card 2 is created, so the card
# and the counter are on one.git alone, and the sync after it has nothing
# left to send -- its pull finds them on the fetch repository.
sub _two_misses_card_2 {
    my ($s) = @_;
    _refuse( $s->{two} );
    my $made = run_karr( '.', '--dir', $s->{a}, 'create', 'the card', '--status', 'todo' );
    _take_again( $s->{two} );
    my $sync = run_karr( '.', '--dir', $s->{a}, 'sync' );
    die 'setup: the sync after the missed write failed: ' . _said($sync) if $sync->{exit};
    die 'setup: one.git has no card 2' if _rev( $s->{one}, $CARD ) eq '';
    die 'setup: two.git has card 2' if _rev( $s->{two}, $CARD ) ne '';
    return $made;
}

plan skip_all => 'a pre-receive hook of a repository in the temp directory does not run here '
    . '(no POSIX shell, or a temp directory mounted noexec)'
    unless _hook_refuses();

# ---------------------------------------------------------------------------
# create: the fetch repository wrote the card, the other URL calls it stale
# ---------------------------------------------------------------------------

subtest 'karr create, the other URL has a card of that number: one card on the fetch repository' => sub {
    my $s = _scene();
    my $a = $s->{a};
    _moves_on( $s, 'two' );

    my $r = run_karr( '.', '--dir', $a, 'create', 'mine', '--status', 'todo' );
    diag _said($r) if $ENV{KARR_TEST_DIAG};
    note 'exit ' . $r->{exit} . ', still to publish: ' . join ' ',
        sort keys %{ App::karr::Git->new( dir => $a )->unpublished_refs('origin') };
    is( $r->{exit}, 0, 'create ends with exit 0' ) or diag _said($r);

    is_deeply( _titles( $s->{one} ), { 1 => 'seed', 2 => 'mine' },
        'the fetch repository holds the card once' ) or diag _said($r);
    is_deeply( _titles($a), { 1 => 'seed', 2 => 'mine' }, 'and so does the clone' );
    like( _data( $s->{one}, $COUNTER ), qr/\A3\s*\z/, 'the id counter moved once' );
    like( $r->{stdout}, qr/^Created task 2\b[^\n]*: mine$/m, 'the card is reported as number 2' )
        or diag _said($r);
    unlike( $r->{stdout}, qr/^Created task 3\b/m, 'and not a second time as number 3' );
    unlike( $r->{stderr}, qr/running it again on top of that/,
        'the command does not run again on top of its own card' ) or diag _said($r);
    unlike( $r->{stderr}, qr/Nothing this command wrote was published/,
        'nor is the card said to be unpublished' );
    is( _titles( $s->{two} )->{2}, 'foreign', 'the other URL keeps its own card 2 (the scenario)' );

    # Not a second card with the next command either.
    my $sync = run_karr( '.', '--dir', $a, 'sync' );
    note 'sync: exit ' . $sync->{exit};
    is_deeply( _titles( $s->{one} ), { 1 => 'seed', 2 => 'mine' },
        'after a sync the fetch repository still holds it once' ) or diag _said($sync);
    is( _rev( $a, $MIRRORED ), _rev( $s->{one}, $CARD ),
        'and the mirror holds what the fetch repository has' );
};

# ---------------------------------------------------------------------------
# edit: the fetch repository wrote the note, the other URL calls it stale
# ---------------------------------------------------------------------------

subtest 'karr edit, the other URL lacks the card: the note is published, and said to be' => sub {
    my $s = _scene();
    my $a = $s->{a};
    _two_misses_card_2($s);

    my $r = run_karr( '.', '--dir', $a, 'edit', '2', '-a', 'K532NOTE' );
    diag _said($r) if $ENV{KARR_TEST_DIAG};
    note 'exit ' . $r->{exit} . ', still to publish: ' . join ' ',
        sort keys %{ App::karr::Git->new( dir => $a )->unpublished_refs('origin') };
    is( $r->{exit}, 0, 'edit ends with exit 0' ) or diag _said($r);

    is( () = _data( $s->{one}, $CARD ) =~ /K532NOTE/g, 1,
        'the note is on the fetch repository, once (the scenario)' ) or diag _said($r);
    like( $r->{stdout}, qr/^Updated task 2\b/m, 'the outcome is reported' ) or diag _said($r);
    unlike( $r->{stdout}, qr/not on the remote/, 'and not as something the remote does not have' )
        or diag _said($r);
    unlike( $r->{stderr}, qr/Nothing this command wrote was published/,
        'the note is not said to be unpublished' ) or diag _said($r);
    unlike( $r->{stderr}, qr/Run the command again/, 'and nobody is told to run the command again' )
        or diag _said($r);
    unlike( $r->{stderr}, qr/taken back/, 'nothing is taken back' );
    is( () = _data( $a, $CARD ) =~ /K532NOTE/g, 1, 'the clone holds the note, once' );

    # Whoever runs it again anyway adds a second note; nothing asked for that.
    my $sync = run_karr( '.', '--dir', $a, 'sync' );
    note 'sync: exit ' . $sync->{exit};
    is( () = _data( $s->{one}, $CARD ) =~ /K532NOTE/g, 1,
        'after a sync the fetch repository still holds the note once' );
    is( _rev( $a, $MIRRORED ), _rev( $s->{one}, $CARD ),
        'and the mirror holds what the fetch repository has' );
};

# ---------------------------------------------------------------------------
# The push itself: two facts
# ---------------------------------------------------------------------------

subtest 'App::karr::Git->push: what the fetch URL took is published, and not mirrored' => sub {
    my $s = _scene();
    my $a = $s->{a};
    _two_misses_card_2($s);

    # A write of this object's own, as a command's is: in its journal.
    my $git = App::karr::Git->new( dir => $a );
    $git->start_journal;
    my $before = _rev( $a, $MIRRORED );
    ok( $git->write_ref( $CARD, $git->read_ref($CARD) . "\nK532NOTE\n" ), 'a note on card 2' );
    my $oid = _rev( $a, $CARD );
    is_deeply( [ $git->journal_refs ], [$CARD], 'which is this object\'s write (precondition)' );

    ok( !$git->push('origin'), 'the push fails' );
    is_deeply( $git->push_stale, [$CARD], 'the other URL calls the card stale' );
    is( _rev( $s->{one}, $CARD ), $oid, 'the fetch repository wrote it (the scenario)' );
    is( _rev( $s->{two}, $CARD ), '', 'the other URL did not (the scenario)' );

    # For the mirror: not every URL took it (k526).
    is( _rev( $a, $MIRRORED ), $before, 'the mirror stays where it was' );
    ok( !$git->push_updated($CARD), 'the card is not updated' );
    ok( exists $git->unpublished_refs('origin')->{$CARD}, 'and goes out again with the next push' );

    # For the command: the fetch repository has it.
    is_deeply( [ $git->landed_own_writes ], [$CARD], 'the card is one of the writes that landed' );
    is_deeply( [ $git->stale_own_writes ], [], 'and no stale write of this command' );
    is_deeply( [ $git->journal_refs ], [], 'so a take-back leaves it alone' );
};

# The other way round: the fetch repository has a card 2 of its own and calls
# this one stale, the other URL writes it. Nobody who fetches sees it, and the
# pull that follows brings the other card 2 in: the command's write is stale,
# to be taken back and made again, as with one push URL.
subtest 'App::karr::Git->push: what only the other URL took is not published' => sub {
    my $s = _scene();
    my $a = $s->{a};
    _moves_on( $s, 'one' );
    my $theirs = _rev( $s->{one}, $CARD );

    my $git = App::karr::Git->new( dir => $a );
    $git->start_journal;
    ok( $git->write_ref( $CARD, "---\nid: 2\ntitle: mine\nstatus: todo\n---\n" ),
        'a card written by this object' );
    my $oid = _rev( $a, $CARD );

    ok( !$git->push('origin'), 'the push fails' );
    is_deeply( $git->push_stale, [$CARD], 'the fetch repository calls the card stale' );
    is( _rev( $s->{one}, $CARD ), $theirs, 'and keeps its own card 2 (the scenario)' );
    is( _rev( $s->{two}, $CARD ), $oid, 'the other URL wrote this one (the scenario)' );
    is( _rev( $a, $MIRRORED ), '', 'the mirror has no card 2' );
    is_deeply( [ $git->landed_own_writes ], [],
        'no write of this command landed: a pull reads the fetch repository' );
    is_deeply( [ $git->stale_own_writes ], [$CARD], 'the card is a stale write of this command' );
    is_deeply( [ $git->journal_refs ], [$CARD], 'and still the command\'s to take back' );
};

# A push that is not stale takes nothing back and nobody runs again on it:
# what is in the clone and not in the mirror is reported as that, and goes
# out again. The fetch repository wrote the card here too, and whether it
# should count as published after such a push as well is an open question;
# this pins what k532 left as it was.
subtest 'App::karr::Git->push: a refusal that is not stale is reported by the mirror' => sub {
    my $s = _scene();
    my $a = $s->{a};
    my $git = App::karr::Git->new( dir => $a );
    $git->start_journal;
    ok( $git->write_ref( $CARD, "---\nid: 2\ntitle: mine\nstatus: todo\n---\n" ),
        'a card written by this object' );
    my $oid = _rev( $a, $CARD );
    _refuse( $s->{two} );

    ok( !$git->push('origin'), 'the push fails' );
    is( $git->push_failure->{class}, 'rejected', 'as a rejection' );
    is_deeply( $git->push_stale, [], 'no ref is stale' );
    is( _rev( $s->{one}, $CARD ), $oid, 'the fetch repository wrote the card (the scenario)' );
    is( _rev( $s->{two}, $CARD ), '', 'the other URL refused it (the scenario)' );
    is( _rev( $a, $MIRRORED ), '', 'the mirror has no card 2' );
    is_deeply( [ $git->landed_own_writes ], [], 'the card is not among the writes that landed' );
    is_deeply( [ $git->journal_refs ], [$CARD], 'and stays in the journal' );
};

# ---------------------------------------------------------------------------
# How many URLs a push goes to
# ---------------------------------------------------------------------------

subtest 'the number of push URLs, as git reads them' => sub {
    my $work = tempdir( 'k532-urls-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    my $c = "$work/c";
    system( 'git', 'init', '-q', $c ) == 0 or die 'git init';
    my $set = sub {
        my (@pairs) = @_;
        system("git -C '$c' config --remove-section remote.origin 2>/dev/null");
        while ( my ( $key, $value ) = splice @pairs, 0, 2 ) {
            system( 'git', '-C', $c, 'config', '--add', "remote.origin.$key", $value ) == 0
                or die "git config --add remote.origin.$key";
        }
        return App::karr::Git->new( dir => $c )->_push_url_count('origin');
    };

    is( $set->( url => '/srv/one.git' ), 1, 'one url' );
    is( $set->( url => '/srv/one.git', url => '/srv/two.git' ), 2, 'two urls' );
    is( $set->( url => '/srv/one.git', pushurl => '/srv/a.git', pushurl => '/srv/b.git' ), 2,
        'two pushurls beside a url' );

    # An empty value takes back what was configured before it.
    $set->( url => '/srv/one.git', pushurl => '/srv/a.git', pushurl => '', pushurl => '/srv/b.git' );
    my $reset = `git -C '$c' remote get-url --push --all origin 2>/dev/null`;
    SKIP: {
        skip 'this git does not read an empty pushurl as a reset', 3
            unless $reset eq "/srv/b.git\n";
        is( $set->( url => '/srv/one.git', pushurl => '/srv/a.git', pushurl => '',
                pushurl => '/srv/b.git' ), 1, 'an empty pushurl resets the list: one URL' );
        is( $set->( url => '/srv/one.git', url => '', url => '/srv/two.git' ), 1,
            'an empty url resets the list: one URL' );
        is( $set->( url => '/srv/one.git', pushurl => '/srv/a.git', pushurl => '' ), 1,
            'a pushurl list reset to nothing: the push goes to the url' );
    }
    is( App::karr::Git->new( dir => $c )->_push_url_count('nowhere'), 0,
        'a remote git does not know: 0, nothing counts as landed' );

    # A remote of the kind git kept in files before it had a config section.
    path("$c/.git/remotes")->mkpath;
    path("$c/.git/remotes/legacy")->spew("URL: /srv/x.git\n");
    is( App::karr::Git->new( dir => $c )->_push_url_count('legacy'), 1,
        'a remote from .git/remotes: one URL' );
};

# ---------------------------------------------------------------------------
# Which block of lines is the fetch URL's
# ---------------------------------------------------------------------------

subtest 'the block of the fetch URL, found by what git prints after "To"' => sub {
    my $work = tempdir( 'k532-to-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
    my $c = "$work/c";
    system( 'git', 'init', '-q', $c ) == 0 or die 'git init';
    my $took = sub {
        my ( $urls, $out ) = @_;
        system("git -C '$c' config --remove-section remote.origin 2>/dev/null");
        for my $pair (@$urls) {
            system( 'git', '-C', $c, 'config', '--add', "remote.origin.$pair->[0]", $pair->[1] ) == 0
                or die "git config --add remote.origin.$pair->[0]";
        }
        return App::karr::Git->new( dir => $c )->_push_porcelain_fetch_took( 'origin', $out );
    };
    my $lines = sub {
        my ( $to, $flag, $why ) = @_;
        return "To $to\n$flag\tabc:$CARD\t$why\n";
    };
    my @stale = ( '!', '[rejected] (stale info)' );
    my @new   = ( '*', '[new reference]' );

    # git prints a URL without its userinfo and an scp-style address without
    # its login (measured with git 2.47 against a stand-in for ssh).
    for my $case (
        [ 'a path',                  '/srv/one.git',               '/srv/one.git' ],
        [ 'an scp-style address',    'me@there:board/one.git',     'there:board/one.git' ],
        [ 'a URL with userinfo',     'https://me:pw@host/one.git', 'https://host/one.git' ],
        [ 'an ssh URL with a login', 'ssh://me@host/srv/one.git',  'ssh://host/srv/one.git' ],
    ) {
        my ( $what, $url, $to ) = @$case;
        my @urls = ( [ url => $url ], [ pushurl => $url ], [ pushurl => '/srv/two.git' ] );
        is_deeply(
            $took->( \@urls, $lines->( $to, @new ) . $lines->( '/srv/two.git', @stale ) . "Done\n" ),
            [$CARD], "$what: the fetch URL took the ref, the other refused it" );
        is_deeply(
            $took->( \@urls, $lines->( $to, @stale ) . $lines->( '/srv/two.git', @new ) . "Done\n" ),
            [], "$what: the fetch URL refused the ref, the other took it" );
    }

    my @two = ( [ url => '/srv/one.git' ], [ pushurl => '/srv/two.git' ], [ pushurl => '/srv/one.git' ] );
    is_deeply(
        $took->( \@two, $lines->( '/srv/two.git', @stale ) . $lines->( '/srv/one.git', @new ) ),
        [$CARD], 'the fetch URL is the second push URL: its block, not the first' );
    is_deeply( $took->( \@two, $lines->( '/srv/one.git', @new ) ), [],
        'one block: nothing beyond what landed' );
    is_deeply(
        $took->( [ [ url => '/srv/zero.git' ], [ pushurl => '/srv/one.git' ], [ pushurl => '/srv/two.git' ] ],
            $lines->( '/srv/one.git', @new ) . $lines->( '/srv/two.git', @stale ) ),
        [], 'the fetch URL is none of the push URLs: nothing' );
    is_deeply(
        $took->( [ [ url => '/srv/one.git' ], [ pushurl => '/srv/one.git' ], [ pushurl => '/srv/one.git' ] ],
            $lines->( '/srv/one.git', @new ) . $lines->( '/srv/one.git', @stale ) ),
        [], 'two blocks under the fetch URL\'s name: nothing' );
};

done_testing;
