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
use TestKarr ();
require_git_c();

use Path::Tiny qw( path );
use TestClosures qw( closures_kill_perl );
use TestDenied qw( new_scene run pushes reset_log );
use App::karr::Git;

# Ticket k420: a ref file that a crash or a full disk left empty or cut short
# exists and cannot be read. libgit2 lists no such ref, so the pull read it as
# absent, and what "absent" means depends on where the ref is:
#
#   among the fetched refs   the remote deleted the card: delete it here too
#   in the mirror            this clone never synced the card: a local edit
#                            counts as changed on both sides, the remote's
#                            older version takes its place
#   on the board             the card was deleted here: keep it deleted
#
# The first never got that far -- the fetch, native or through the git CLI,
# refuses to write over a broken ref, and the pull ends there. The other two
# went through at exit 0. A pull that meets such a ref stops before it decides
# anything and names the ref.

my %AT = (
    fetched => 'refs/karr-local/fetched/origin/tasks/1/data',
    mirror  => 'refs/karr-remote/origin/tasks/1/data',
    board   => 'refs/karr/tasks/1/data',
);
my %DAMAGE = (
    'zero-length' => q{},
    'garbage'     => "\x00\xff\x13 not an oid\n",
    'half an oid' => '0123456789abcdef0123',
);
my @KINDS = sort keys %DAMAGE;

# Read natively: `git for-each-ref` warns about every broken ref it skips.
sub oids {
    my ( $repo, $prefix ) = @_;
    return App::karr::Git->new( dir => $repo )->ref_oids($prefix) || {};
}

sub git_ok {
    my ( $dir, @args ) = @_;
    is system( 'git', '-C', $dir, @args ), 0, "git $args[0]";
}

# seed 2, and card 1 changed where %opt says: in this clone without a push
# (local), or on the origin by a second clone (remote).
sub scene {
    my (%opt) = @_;
    my $s = new_scene( seed => 2 );
    if ( $opt{local} ) {
        is run( $s, qw( edit 1 -a local-note --local-only ) )->{exit}, 0,
            'card 1 is changed here and not pushed';
    }
    if ( $opt{remote} ) {
        my $b = "$s->{work}/b";
        system("git clone -q '$s->{origin}' '$b' 2>/dev/null");
        system( 'git', '-C', $b, 'config', 'user.email', 'b@karr.test' );
        system( 'git', '-C', $b, 'config', 'user.name',  'agent-b' );
        is run( { clone => $b }, 'sync' )->{exit}, 0, 'a second clone has the board';
        is run( { clone => $b }, qw( edit 1 -a remote-note ) )->{exit}, 0,
            'and changes card 1 on the origin';
    }
    return $s;
}

# Damage the ref file and note what both repositories hold, as karr reads it.
sub damage {
    my ( $s, $where, $kind ) = @_;
    my $file = path("$s->{clone}/.git/$AT{$where}");
    ok $file->is_file, "$AT{$where} is a loose ref file" or return;
    $file->spew_raw( $DAMAGE{$kind} );
    reset_log($s);
    return {
        file   => $file,
        bytes  => $DAMAGE{$kind},
        clone  => oids( $s->{clone},  'refs/karr/' ),
        origin => oids( $s->{origin}, 'refs/karr/' ),
    };
}

# The pull ended in an error that names the ref, and nothing moved.
sub refused {
    my ( $s, $r, $where, $was ) = @_;
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/\Q$AT{$where}\E/, 'the ref is named';
    is_deeply oids( $s->{clone}, 'refs/karr/' ), $was->{clone}, 'the board here is as it was';
    is $was->{file}->slurp_raw, $was->{bytes}, 'the ref file is not touched';
    is_deeply oids( $s->{clone}, 'refs/karr-conflict/' ), {}, 'nothing is parked';
    is_deeply oids( $s->{origin}, 'refs/karr/' ), $was->{origin}, 'the origin is as it was';
    is pushes($s), 0, 'no push is started';
    diag $r->{stderr} if $ENV{KARR_TEST_DIAG};
    return;
}

# What karr itself says about such a ref, where the fetch does not get there
# first.
sub says_unreadable {
    my ( $r, $where ) = @_;
    like $r->{stderr}, qr/^karr: could not read \Q$AT{$where}\E \(/m, 'karr says it cannot read it';
    like $r->{stderr}, qr/stopped before reconciling, and nothing was pushed/, 'and that nothing moved';
    like $r->{stderr}, qr/Delete the file \.git\/\Q$AT{$where}\E/, 'and which file to delete';
    unlike $r->{stderr}, qr/Another karr process|\.lock|Clear the lock/, 'it blames no lock';
    unlike $r->{stderr}, qr/ at \S+ line \d+|Trace begun/, 'and shows no call site';
    return;
}

for my $native ( 1, 0 ) {
    my $route = $native ? 'native' : 'with the git CLI fallback';
    for my $kind (@KINDS) {
        subtest "$route, $kind: fetched ref" => sub {
            plan skip_all => $TestClosures::NO_CLOSURES if $native && closures_kill_perl();
            local $ENV{KARR_NO_CLI_FALLBACK} = $native ? 1 : '';
            my $s   = scene();
            my $was = damage( $s, 'fetched', $kind ) or return;
            my $r   = run( $s, 'sync' );
            refused( $s, $r, 'fetched', $was );
            like $r->{stderr}, qr/Pull failed after 3 attempts\. Nothing was changed\./,
                'the fetch refuses it, three times';
            ok $was->{clone}{ $AT{board} }, 'card 1 is still on the board';
        };

        subtest "$route, $kind: mirror ref, with a local edit" => sub {
            plan skip_all => $TestClosures::NO_CLOSURES if $native && closures_kill_perl();
            local $ENV{KARR_NO_CLI_FALLBACK} = $native ? 1 : '';
            my $s   = scene( local => 1 );
            my $was = damage( $s, 'mirror', $kind ) or return;
            my $r   = run( $s, 'sync' );
            refused( $s, $r, 'mirror', $was );
            says_unreadable( $r, 'mirror' );
            isnt $was->{clone}{ $AT{board} }, $was->{origin}{ $AT{board} },
                'the local edit is what the board still holds';
        };

        subtest "$route, $kind: board ref" => sub {
            plan skip_all => $TestClosures::NO_CLOSURES if $native && closures_kill_perl();
            local $ENV{KARR_NO_CLI_FALLBACK} = $native ? 1 : '';
            my $s   = scene();
            my $was = damage( $s, 'board', $kind ) or return;
            my $r   = run( $s, 'sync' );
            refused( $s, $r, 'board', $was );
            says_unreadable( $r, 'board' );
            like $r->{stderr}, qr/'git update-ref \Q$AT{board}\E \Q$AT{mirror}\E'/,
                'and how to put the last synced version back';
        };
    }

    # With news to fetch the native fetch reads every ref and refuses; the git
    # CLI fetch fails once and the second attempt gets to the reconciliation,
    # which used to blame a lock for the ref it could not write.
    subtest "$route: board ref, card changed on the origin" => sub {
        plan skip_all => $TestClosures::NO_CLOSURES if $native && closures_kill_perl();
        local $ENV{KARR_NO_CLI_FALLBACK} = $native ? 1 : '';
        my $s   = scene( remote => 1 );
        my $was = damage( $s, 'board', 'zero-length' ) or return;
        my $r   = run( $s, 'sync' );
        refused( $s, $r, 'board', $was );
        unlike $r->{stderr}, qr/Another karr process|Clear the lock/, 'no lock is blamed';
    };
}

for my $where (qw( mirror board )) {
    subtest "$where ref, nothing changed anywhere: sync --pull" => sub {
        my $s   = scene();
        my $was = damage( $s, $where, 'zero-length' ) or return;
        my $r   = run( $s, qw( sync --pull ) );
        refused( $s, $r, $where, $was );
        says_unreadable( $r, $where );
    };

    subtest "$where ref: a writing command stops at its pull" => sub {
        my $s   = scene();
        my $was = damage( $s, $where, 'zero-length' ) or return;
        my $r   = run( $s, qw( edit 2 -a note ) );
        refused( $s, $r, $where, $was );
        says_unreadable( $r, $where );
        is $r->{stdout}, q{}, 'and says nothing of an update';
    };
}

# The reconciliation itself, past the fetch that shields it: a fetched ref it
# cannot read is not a card the remote deleted.
for my $kind (@KINDS) {
    subtest "the plan, $kind fetched ref" => sub {
        my $s = scene();
        damage( $s, 'fetched', $kind ) or return;
        my $git  = App::karr::Git->new( dir => $s->{clone} );
        my @plan = eval {
            $git->_mirror_plan( App::karr::Git::BOARD_ROOT(),
                $git->_mirror_prefix('origin'), $git->_fetch_prefix('origin') );
        };
        like $@, qr/^karr: could not read \Q$AT{fetched}\E \(/, 'it dies naming the ref'
            or diag explain \@plan;
        unlike $@, qr/git update-ref/, 'with nothing to restore: the next fetch writes it';
    };
}

subtest 'the advice ends it: mirror ref' => sub {
    my $s   = scene();
    my $was = damage( $s, 'mirror', 'zero-length' ) or return;
    is run( $s, 'sync' )->{exit}, 1, 'refused';
    $was->{file}->remove;
    my $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'with the file deleted it syncs' or diag $r->{stderr};
    is oids( $s->{clone}, 'refs/karr-remote/' )->{ $AT{mirror} }, $was->{clone}{ $AT{board} },
        'and the mirror has the card again';
};

subtest 'the advice ends it: mirror ref, with a local edit' => sub {
    my $s   = scene( local => 1 );
    my $was = damage( $s, 'mirror', 'zero-length' ) or return;
    is run( $s, 'sync' )->{exit}, 1, 'refused';
    $was->{file}->remove;
    my $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'with the file deleted it syncs' or diag $r->{stderr};
    like $r->{stderr}, qr/both changed tasks\/1\/data/, 'the edit counts as a conflict, and is said';
    is oids( $s->{clone}, 'refs/karr-conflict/' )->{'refs/karr-conflict/origin/tasks/1/data'},
        $was->{clone}{ $AT{board} }, 'and is kept';
};

for my $changed ( 0, 1 ) {
    subtest 'the advice ends it: board ref' . ( $changed ? ', card changed on the origin' : '' ) => sub {
        my $s   = scene( remote => $changed );
        my $was = damage( $s, 'board', 'zero-length' ) or return;
        is run( $s, 'sync' )->{exit}, 1, 'refused';
        $was->{file}->remove;
        git_ok( $s->{clone}, 'update-ref', $AT{board}, $AT{mirror} );
        my $r = run( $s, 'sync' );
        is $r->{exit}, 0, 'with the file deleted and the ref restored it syncs' or diag $r->{stderr};
        my $here = oids( $s->{clone}, 'refs/karr/' );
        ok $here->{ $AT{board} }, 'card 1 is back';
        is_deeply $here, oids( $s->{origin}, 'refs/karr/' ), 'both sides agree';
        is_deeply oids( $s->{clone}, 'refs/karr-conflict/' ), {}, 'and nothing is parked';
    };
}

# The advice has to name the file where it is. A linked worktree has a file for
# .git and its refs in the clone's git directory; a bare repository and one
# cloned with --separate-git-dir have no .git directory either.

# The path the message tells to delete, as someone in $dir would open it.
sub named_file {
    my ( $r, $dir ) = @_;
    my ($name) = $r->{stderr} =~ /^Delete the file (.+?)(?:, then put .*|\.)$/m;
    return unless defined $name;
    return ( $name, path($name)->absolute($dir) );
}

# Each layout returns where karr is run and the git directory holding the refs.
my %LAYOUT = (
    'an ordinary clone' => sub {
        my ($s) = @_;
        return ( $s->{clone}, "$s->{clone}/.git" );
    },
    'a subdirectory of the clone' => sub {
        my ($s) = @_;
        path("$s->{clone}/sub")->mkpath;
        return ( "$s->{clone}/sub", "$s->{clone}/.git" );
    },
    'a linked worktree' => sub {
        my ($s) = @_;
        git_ok( $s->{clone}, qw( -c user.name=a -c user.email=a@karr.test
            commit -q --allow-empty -m base ) );
        git_ok( $s->{clone}, qw( worktree add -q --detach ), "$s->{work}/wt" );
        return ( "$s->{work}/wt", "$s->{clone}/.git" );
    },
    'a bare repository' => sub {
        my ($s) = @_;
        return clone_as( $s, 'bare', '--bare' );
    },
    'a clone with a separate git directory' => sub {
        my ($s) = @_;
        return clone_as( $s, 'split', "--separate-git-dir=$s->{work}/split.git" );
    },
);

sub clone_as {
    my ( $s, $name, $option ) = @_;
    my $dir = "$s->{work}/$name";
    is system("git clone -q '$option' '$s->{origin}' '$dir' 2>/dev/null"), 0, "git clone $name";
    git_ok( $dir, qw( config user.email c@karr.test ) );
    git_ok( $dir, qw( config user.name agent-c ) );
    is run( { clone => $dir }, 'sync' )->{exit}, 0, 'it has the board';
    return ( $dir, $name eq 'bare' ? $dir : "$s->{work}/$name.git" );
}

my %NAMED = (
    'an ordinary clone' => sub { qr/\A\.git\/\Q$_[0]\E\z/ },
    'a bare repository' => sub { qr/\A\Q$_[0]\E\z/ },
);

for my $layout ( sort keys %LAYOUT ) {
    for my $where (qw( mirror board )) {
        subtest "$layout, $where ref: the named file is the damaged one" => sub {
            my $s = scene();
            my ( $dir, $gitdir ) = $LAYOUT{$layout}->($s);
            my $file = path("$gitdir/$AT{$where}");
            ok $file->is_file, "$AT{$where} is a loose ref file" or return;
            $file->spew_raw(q{});

            my $r = run( { clone => $dir }, qw( sync --pull ) );
            is $r->{exit}, 1, 'refused';
            my ( $name, $found ) = named_file( $r, $dir );
            ok defined $name, 'a file is named' or return diag $r->{stderr};
            ok -f "$found" && $found->realpath eq $file->realpath, 'and it is the damaged file'
                or return diag $r->{stderr};
            like $name, $NAMED{$layout}->( $AT{$where} ), 'relative to where karr ran'
                if $NAMED{$layout};
            diag $r->{stderr} if $ENV{KARR_TEST_DIAG};

            $found->remove;
            git_ok( $dir, 'update-ref', $AT{board}, $AT{mirror} ) if $where eq 'board';
            my $again = run( { clone => $dir }, 'sync' );
            is $again->{exit}, 0, 'and the advice ends it' or diag $again->{stderr};
        };
    }
}

# refs/karr-foundation/ is reconciled by the same plan.
subtest 'a mirror ref of the fleet namespace' => sub {
    my $s    = scene();
    my $ref  = 'refs/karr-foundation/chain/k420';
    my $slot = 'refs/karr-local/foundation-remote/origin/chain/k420';
    git_ok( $s->{clone}, 'update-ref', $ref, $AT{board} );
    is run( $s, 'sync' )->{exit}, 0, 'a fleet ref is on the origin';
    my $file = path("$s->{clone}/.git/$slot");
    ok $file->is_file, 'its mirror slot is a loose ref file' or return;
    $file->spew_raw(q{});
    my $origin = oids( $s->{origin}, 'refs/karr-foundation/' );

    my $r = run( $s, 'sync' );
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/^karr: could not read \Q$slot\E \(/m, 'the ref is named';
    is_deeply oids( $s->{origin}, 'refs/karr-foundation/' ), $origin, 'the origin is as it was';
    ok oids( $s->{clone}, 'refs/karr-foundation/' )->{$ref}, 'the fleet ref is still here';
};

done_testing;
