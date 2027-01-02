#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr qw( run_karr run_karr_stdin );
require_git_c();

use File::Temp qw( tempdir );
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Encoding qw( json_decode );
use App::karr::Task;

# Ticket k465: a card whose payload is no task -- written by another client, by
# `restore` of a hand-edited backup or by git plumbing -- took down every
# command that reads the board with a raw multi-line YAML::XS dump or a Moo
# "Missing required arguments ... at lib/App/karr/Git.pm line N", naming no
# card, and `karr delete` could not remove it because it parsed the card first.
# The only way out was `git update-ref -d`.
#
# The rule pinned here:
#
#   * a command that has to read such a card fails as before (exit 1), and says
#     so in one line naming the task and its ref. Whether a board walk should
#     skip the card and carry on is a separate decision (k477), not made here;
#   * `karr delete ID` removes it, guarded by the ref's object id. A card that
#     cannot be read has no readable claim, so the claim rule has nothing to
#     apply to;
#   * a payload with no `id` key is not such a card: its ref is its id (k464).

my $BROKEN_YAML = <<'CARD';
---
id: 6
title: Broken
status: todo
claimed_by: somebody-else
claimed_at: 2099-01-01T00:00:00Z
tags: [a, b
---

A card another client wrote.
CARD

my $NO_FRONTMATTER = "just some text, no frontmatter block\n";

my $NO_TITLE = "---\nid: 6\nstatus: todo\n---\n";

my $NO_ID = <<'CARD';
---
title: No id here
status: todo
priority: medium
---

Written without an id key.
CARD

my $UNREADABLE = qr{\ATask 6 cannot be read \(refs/karr/tasks/6/data\): \S[^\n]*\n\z};

sub data_ref { return 'refs/karr/tasks/' . $_[0] . '/data' }

# Cards 1..5 and whatever %plant names, written as the raw payload of its ref.
sub scene {
    my (%plant) = @_;
    my $repo = tempdir( CLEANUP => 1 );
    for my $args ( [ 'init', '-q', $repo ],
        [ '-C', $repo, 'config', 'user.email', 'test@example.com' ],
        [ '-C', $repo, 'config', 'user.name',  'Test User' ] )
    {
        system( 'git', @$args ) == 0 or die "git @$args";
    }
    my $init = run_karr( $repo, 'init', '--name', 'Unparseable Board' );
    is $init->{exit}, 0, 'karr init' or diag $init->{stderr};

    my $git = App::karr::Git->new( dir => $repo );
    my @titles = qw( One Two Three Four Five );
    $git->save_task_ref(
        App::karr::Task->new( id => $_, title => $titles[ $_ - 1 ], status => 'todo' ) )
        for 1 .. 5;
    $git->write_ref( data_ref($_), $plant{$_} ) for sort keys %plant;
    return ( $repo, $git );
}

sub task_ids {
    my ($git) = @_;
    return [ App::karr::Git->new( dir => $git->dir->stringify )->list_task_refs ];
}

# The card at a ref as it is stored, untouched by any parser.
sub stored {
    my ( $git, $id ) = @_;
    return App::karr::Git->new( dir => $git->dir->stringify )->read_ref( data_ref($id) );
}

sub healthy_cards {
    my ($git) = @_;
    return { map { $_ => stored( $git, $_ ) } 1 .. 5 };
}

# The one line a command that had to read card 6 says.
sub names_the_card {
    my ( $line, $what ) = @_;
    like "$line\n", $UNREADABLE, "$what: the error names task 6 and its ref";
    unlike $line, qr/ at \S+ line \d+/, '... with no call site';
    unlike $line, qr/\.pm\b|lib\/App/,   '... and no module path';
    return;
}

# ---- the reading commands ---------------------------------------------------

for my $case (
    [ 'list',           [qw( list )] ],
    [ 'list --compact', [qw( list --compact )] ],
    [ 'list --json',    [qw( list --json )] ],
    [ 'board',          [qw( board )] ],
    [ 'show 6',         [qw( show 6 )] ],
    [ 'pick',           [qw( pick --claim agent-a )] ],
    [ 'context',        [qw( context )] ],
    [ 'metrics',        [qw( metrics )] ],
    )
{
    my ( $name, $argv ) = @$case;
    subtest "$name on a board with an unparseable card 6" => sub {
        my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );
        my $before = stored( $git, 6 );

        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 1, 'exit 1, as before' or diag $r->{stderr};
        my @lines = split /\n/, $r->{stderr};
        is scalar @lines, 1, 'exactly one line on STDERR' or diag $r->{stderr};
        names_the_card( $lines[0] // '', $name );
        like $lines[0] // '', qr/YAML/, '... and says it is the YAML';
        is $r->{stdout}, '', 'nothing on STDOUT';
        is stored( $git, 6 ), $before, 'the card is as it was';
    };
}

# ---- the commands that work on one card through the batch runner -------------
#
# archive, edit and move have to read the card to change it, so they cannot
# succeed. Each says the same line for id 6, followed by the batch runner's own
# summary as for any other failed id.

for my $case (
    [ 'archive 6',   [qw( archive 6 )] ],
    [ 'edit 6',      [qw( edit 6 -a note )] ],
    [ 'move 6 done', [qw( move 6 done )] ],
    )
{
    my ( $name, $argv ) = @$case;
    subtest "$name cannot read the card and says which" => sub {
        my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );
        my $before = stored( $git, 6 );

        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 1, 'exit 1, as before' or diag $r->{stderr};
        my @lines = split /\n/, $r->{stderr};
        is scalar @lines, 2, 'the error and the batch summary, nothing else'
            or diag $r->{stderr};
        names_the_card( $lines[0] // '', $name );
        is $lines[1], '1 of 1 ids failed', 'the batch summary is the usual one';
        is stored( $git, 6 ), $before, 'the card is as it was';
        is_deeply task_ids($git), [ 1 .. 6 ], 'no ref came or went';
    };
}

# ---- delete -----------------------------------------------------------------

subtest 'delete 6 --yes removes the unparseable card' => sub {
    my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );
    my $healthy = healthy_cards($git);

    # The payload says `claimed_by: somebody-else`, in YAML nobody can read: no
    # --claim is passed and none is needed.
    my $r = run_karr( $repo, qw( delete 6 --yes ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    is $r->{stdout}, "Deleted task 6: (unreadable card)\n",
        'the usual outcome line, saying what the card was where its title would stand';
    is $r->{stderr}, '', 'nothing on STDERR';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone, cards 1..5 stand';
    is_deeply healthy_cards($git), $healthy, '... exactly as they were';

    my $list = run_karr( $repo, qw( list --compact ) );
    is $list->{exit}, 0, 'and the board reads again' or diag $list->{stderr};
    is scalar( () = $list->{stdout} =~ /^#\d+/mg ), 5, '... with its five cards';
};

subtest 'delete 6 --yes --json reports id 6' => sub {
    my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );

    my $r = run_karr( $repo, qw( delete 6 --yes --json ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    my $out = eval { json_decode( $r->{stdout} ) } || {};
    $out = $out->[0] if ref $out eq 'ARRAY';
    is $out->{id}, 6, 'the payload says 6';
    ok $out->{deleted}, '... deleted';
    ok exists $out->{title} && !defined $out->{title},
        '... with the usual title key, null: there is no title to read';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
};

subtest 'delete 6 asks first, and the question names the card' => sub {
    my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );

    my $no = run_karr_stdin( $repo, "n\n", qw( delete 6 ) );
    is $no->{exit}, 0, 'answering n exits 0' or diag $no->{stderr};
    is $no->{stderr}, 'Delete task 6: (unreadable card)? [y/N] ',
        'the usual question, saying what the card is where its title would stand';
    is $no->{stdout}, "Skipped task 6: (unreadable card)\n", 'n is answered as always';
    is_deeply task_ids($git), [ 1 .. 6 ], '... and keeps the ref';

    my $yes = run_karr_stdin( $repo, "y\n", qw( delete 6 ) );
    is $yes->{exit}, 0, 'answering y exits 0' or diag $yes->{stderr};
    is_deeply task_ids($git), [ 1 .. 5 ], 'y removes it';
};

# Each is deleted without the other being read: two such cards used to lock
# each other in.
subtest 'two unparseable cards are deleted one after the other' => sub {
    my ( $repo, $git ) = scene( 6 => $BROKEN_YAML, 7 => $NO_FRONTMATTER );

    my $six = run_karr( $repo, qw( delete 6 --yes ) );
    is $six->{exit}, 0, 'delete 6 exits 0' or diag $six->{stderr};
    is_deeply task_ids($git), [ 1 .. 5, 7 ], 'ref 6 is gone';

    my $seven = run_karr( $repo, qw( delete 7 --yes ) );
    is $seven->{exit}, 0, 'delete 7 exits 0' or diag $seven->{stderr};
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 7 is gone';
};

subtest 'delete 6,2 --yes removes both in one batch' => sub {
    my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );

    my $r = run_karr( $repo, 'delete', '6,2', '--yes' );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    like $r->{stdout}, qr/^Deleted task 2: Two$/m, 'the healthy card is reported as always';
    is_deeply task_ids($git), [ 1, 3, 4, 5 ], 'both refs are gone';
};

# Not a decision about k477: deleting a healthy card warns about the cards that
# depend on it, which is a walk over the whole board, and a walk that meets the
# unparseable card fails like every other one -- with its name.
subtest 'delete 1 --yes beside an unparseable card fails naming card 6' => sub {
    my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );

    my $r = run_karr( $repo, qw( delete 1 --yes ) );
    is $r->{exit}, 1, 'exit 1, as before' or diag $r->{stderr};
    my @lines = split /\n/, $r->{stderr};
    names_the_card( $lines[0] // '', 'delete 1' );
    is_deeply task_ids($git), [ 1 .. 6 ], 'nothing was deleted';
};

# ---- healthy cards beside it ------------------------------------------------

subtest 'show 1 and edit 1 work beside an unparseable card' => sub {
    my ( $repo, $git ) = scene( 6 => $BROKEN_YAML );
    my $before = stored( $git, 6 );

    my $show = run_karr( $repo, qw( show 1 ) );
    is $show->{exit}, 0, 'show 1 exits 0' or diag $show->{stderr};
    like $show->{stdout}, qr/^Task #1: One$/m, '... and shows card 1';
    is $show->{stderr}, '', '... saying nothing about a card it did not read';

    my $edit = run_karr( $repo, qw( edit 1 -a note ) );
    is $edit->{exit}, 0, 'edit 1 exits 0' or diag $edit->{stderr};
    like stored( $git, 1 ), qr/^note$/m, '... and the note is on card 1';
    is $edit->{stderr}, '', '... saying nothing about a card it did not read';

    is stored( $git, 6 ), $before, 'card 6 is as it was';
};

# ---- the other ways a payload is no task ------------------------------------

for my $case (
    [ 'broken YAML',    $BROKEN_YAML,    qr/YAML/ ],
    [ 'no frontmatter', $NO_FRONTMATTER, qr/Invalid task format/ ],
    [ 'no title',       $NO_TITLE,       qr/title/ ],
    )
{
    my ( $name, $payload, $reason ) = @$case;
    subtest "a payload with $name: one line from the loaders, and delete removes it" => sub {
        my ( $repo, $git ) = scene( 6 => $payload );

        my $died = eval { $git->load_task_ref(6); 1 } ? '' : "$@";
        like $died, $UNREADABLE, 'load_task_ref(6) dies with the one line';
        like $died, $reason, '... that carries the reason';

        my $store = App::karr::BoardStore->new( git => $git );
        my $walk = eval { $store->load_tasks; 1 } ? '' : "$@";
        like $walk, $UNREADABLE, 'load_tasks dies with the same line';

        my $show = run_karr( $repo, qw( show 6 ) );
        is $show->{exit}, 1, 'show 6 exits 1' or diag $show->{stderr};
        my @lines = split /\n/, $show->{stderr};
        is scalar @lines, 1, '... with exactly one line on STDERR' or diag $show->{stderr};
        names_the_card( $lines[0] // '', 'show 6' );

        my $delete = run_karr( $repo, qw( delete 6 --yes ) );
        is $delete->{exit}, 0, 'delete 6 --yes exits 0' or diag $delete->{stderr};
        is_deeply task_ids($git), [ 1 .. 5 ], '... and ref 6 is gone';
    };
}

# ---- a payload with no id key -----------------------------------------------
#
# The ref is the card's identity (k464), so a payload that names no id is card 6
# like one that names another: it loads, and the one line k464 says about such a
# payload is said about this one.

my $NO_ID_NAMED = qr{^karr: refs/karr/tasks/6/data carries no usable id in its frontmatter; it is card 6\b.*$}m;

subtest 'a card with no id key is the card its ref says' => sub {
    my ( $repo, $git ) = scene( 6 => $NO_ID );

    my $list = run_karr( $repo, qw( list --compact ) );
    is $list->{exit}, 0, 'list --compact exits 0' or diag $list->{stderr};
    like $list->{stdout}, qr/^#6\s.* No id here$/m, 'the card is row 6';
    my @lines = split /\n/, $list->{stderr};
    is scalar @lines, 1, 'one line on STDERR' or diag $list->{stderr};
    like $list->{stderr}, $NO_ID_NAMED, '... the one k464 says about a payload with no usable id';

    my $json = run_karr( $repo, qw( list --json ) );
    is $json->{exit}, 0, 'list --json exits 0' or diag $json->{stderr};
    my $rows = eval { json_decode( $json->{stdout} ) } || [];
    my %by_title = map { $_->{title} => $_ } @$rows;
    is $by_title{'No id here'}{id}, 6, 'list --json gives it id 6';

    my $show = run_karr( $repo, qw( show 6 ) );
    is $show->{exit}, 0, 'show 6 exits 0' or diag $show->{stderr};
    like $show->{stdout}, qr/^Task #6: No id here$/m, '... and shows the card';

    my $edit = run_karr( $repo, qw( edit 6 -a note ) );
    is $edit->{exit}, 0, 'edit 6 exits 0' or diag $edit->{stderr};
    like stored( $git, 6 ), qr/^note$/m, '... and the note is on ref 6';
    unlike stored( $git, 6 ), qr/^id: [0-9]/m,
        '... in a payload that still names no id: a write does not decide one (k464)';
    is_deeply task_ids($git), [ 1 .. 6 ], 'no ref came or went';

    my $again = run_karr( $repo, qw( show 6 ) );
    is $again->{exit}, 0, 'the card still reads after the write' or diag $again->{stderr};

    my $delete = run_karr( $repo, qw( delete 6 --yes ) );
    is $delete->{exit}, 0, 'delete 6 --yes exits 0' or diag $delete->{stderr};
    like $delete->{stdout}, qr/^Deleted task 6: No id here$/m, '... under its title';
    is_deeply task_ids($git), [ 1 .. 5 ], '... and ref 6 is gone';
};

subtest 'Task: no id key is an id only where a ref gives one' => sub {
    my $bare = eval { App::karr::Task->from_string($NO_ID); 1 } ? '' : "$@";
    like $bare, qr/Missing required arguments: id\b/,
        'a bare document with no id and no ref still is no task';

    my $task = eval { App::karr::Task->from_string( $NO_ID, ref_id => 6 ) };
    ok $task, 'with a ref the document is a task' or do { diag $@; return };
    is $task->id, 6, '... whose id is the ref id';
    ok $task->has_frontmatter_id, 'the payload is recorded as disagreeing with its ref';
    ok !defined $task->frontmatter_id, '... with no id of its own';
    is $task->to_json_hash->{id}, 6, 'JSON carries the ref id';
};

done_testing;
