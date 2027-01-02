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
use POSIX ();
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Cmd::Delete;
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
#   * `karr delete ID` removes it, guarded by the ref's object id. Where the
#     frontmatter can be read although the card cannot, the claim rule applies
#     to what it says, as on any card; where nothing can be read there is no
#     claim to apply it to, whatever the raw text looks like;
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
    # --claim is passed and none is needed. The raw text is not searched for a
    # claim.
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

# ---- a claim on a card that cannot be read -----------------------------------
#
# "Cannot be read" means "does not construct as a task", and that is wider than
# "nothing readable": a frontmatter that parses and says `tags: urgent` is no
# task, and says who holds the card all the same. `delete 6 --yes` from another
# agent removed such a card, exit 0, past the rule that a claimed card takes
# writes only from its claimer. The claim rule is the one every card gets --
# the holder's own name passes, an expired claim blocks nobody, a card in a
# terminal status is not guarded -- applied to the claim fields of the
# frontmatter.

sub stamp { return POSIX::strftime( '%Y-%m-%dT%H:%M:%SZ', gmtime( time - ( $_[0] // 0 ) ) ) }

# Valid YAML, invalid as a card: `tags` is a single value where the list goes.
sub invalid_card {
    my (@lines) = @_;
    return join '', "---\n", "id: 6\n", "title: Claimed and invalid\n",
        ( map { "$_\n" } @lines ), "tags: urgent\n", "---\n", "\n",
        "A card another client wrote.\n";
}

sub claimed_card {
    my (%opt) = @_;
    return invalid_card(
        'status: ' . ( $opt{status} // 'todo' ),
        'claimed_by: someone',
        ( exists $opt{claimed_at}
            ? ( defined $opt{claimed_at} ? 'claimed_at: ' . $opt{claimed_at} : () )
            : 'claimed_at: ' . stamp() ),
    );
}

sub oid_of {
    my ( $git, $id ) = @_;
    my ($oid) = App::karr::Git->new( dir => $git->dir->stringify )
        ->read_ref_with_oid( data_ref($id) );
    return $oid;
}

# The refusal for a card that cannot be read: the holder and the command that
# would have worked. `karr edit 6 --release`, which every other refusal offers
# first, has to read the card and is left out.
sub refusal {
    my (@argv) = @_;
    return "Task 6 is claimed by someone:\n"
        . "  karr @argv --claim someone\n1 of 1 ids failed\n";
}

subtest 'the card is one no command can read' => sub {
    my ( $repo, $git ) = scene( 6 => claimed_card() );

    my $show = run_karr( $repo, qw( show 6 ) );
    is $show->{exit}, 1, 'show 6 exits 1' or diag $show->{stderr};
    names_the_card( ( split /\n/, $show->{stderr} )[0] // '', 'show 6' );
    like $show->{stderr}, qr/'tags' must be a list/, '... for the single value in tags';
};

for my $case (
    [ 'with no name',      [] ],
    [ "under another name", [qw( --claim other-agent )] ],
    )
{
    my ( $name, $claim ) = @$case;
    subtest "delete 6 --yes $name is refused on a claimed card that cannot be read" => sub {
        my ( $repo, $git ) = scene( 6 => claimed_card() );
        my ( $before, $oid ) = ( stored( $git, 6 ), oid_of( $git, 6 ) );

        my $r = run_karr( $repo, qw( delete 6 --yes ), @$claim );
        is $r->{exit}, 1, 'exit 1' or diag $r->{stderr};
        is $r->{stderr}, refusal(qw( delete 6 --yes )),
            'the refusal names the holder and the command that would have worked, and no release';
        is $r->{stdout}, '', 'nothing on STDOUT';
        is oid_of( $git, 6 ), $oid, 'the ref is where it was';
        is stored( $git, 6 ), $before, '... with the card as it was';
        is_deeply task_ids($git), [ 1 .. 6 ], 'no ref came or went';
    };
}

subtest 'delete 6 --yes --json is refused the same way' => sub {
    my ( $repo, $git ) = scene( 6 => claimed_card() );
    my $oid = oid_of( $git, 6 );

    my $r = run_karr( $repo, qw( delete 6 --yes --json ) );
    is $r->{exit}, 1, 'exit 1' or diag $r->{stderr};
    my $out = eval { json_decode( $r->{stdout} ) } || {};
    $out = $out->[0] if ref $out eq 'ARRAY';
    is_deeply $out, { id => 6, error => 'Task 6 is claimed by someone' },
        'the payload is the error every refused id gets';
    is oid_of( $git, 6 ), $oid, 'the ref is where it was';
};

subtest 'delete 6 is refused before the question is asked' => sub {
    my ( $repo, $git ) = scene( 6 => claimed_card() );
    my $oid = oid_of( $git, 6 );

    my $r = run_karr_stdin( $repo, "y\n", qw( delete 6 ) );
    is $r->{exit}, 1, 'exit 1' or diag $r->{stderr};
    is $r->{stderr}, refusal(qw( delete 6 )), 'the refusal, and no question in front of it';
    is oid_of( $git, 6 ), $oid, 'the ref is where it was';
};

subtest 'the holder deletes its own card that cannot be read' => sub {
    my ( $repo, $git ) = scene( 6 => claimed_card() );
    my $healthy = healthy_cards($git);

    my $r = run_karr( $repo, qw( delete 6 --yes --claim someone ) );
    is $r->{exit}, 0, '--claim someone: exit 0' or diag $r->{stderr};
    is $r->{stdout}, "Deleted task 6: (unreadable card)\n", 'the usual outcome line';
    is $r->{stderr}, '', 'nothing on STDERR';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    is_deeply healthy_cards($git), $healthy, 'cards 1..5 are as they were';

    ( $repo, $git ) = scene( 6 => claimed_card() );
    my $env = do {
        local $ENV{KARR_CLAIM} = 'someone';
        run_karr( $repo, qw( delete 6 --yes --json ) );
    };
    is $env->{exit}, 0, 'KARR_CLAIM=someone: exit 0' or diag $env->{stderr};
    my $out = eval { json_decode( $env->{stdout} ) } || {};
    $out = $out->[0] if ref $out eq 'ARRAY';
    is $out->{id}, 6, '--json says 6';
    ok $out->{deleted}, '... deleted';
    ok exists $out->{title} && !defined $out->{title}, '... title null, as for any such card';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
};

subtest 'an expired claim on a card that cannot be read blocks nobody' => sub {
    my $at = stamp(7200);   # claim_timeout is 1h on a default board
    my ( $repo, $git ) = scene( 6 => claimed_card( claimed_at => $at ) );

    my $r = run_karr( $repo, qw( delete 6 --yes ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    is $r->{stdout}, "Deleted task 6: (unreadable card)\n", 'the usual outcome line';
    is $r->{stderr},
        "Warning: task 6: overriding the expired claim held by someone (claimed $at)\n",
        'and the override is said, as on any card';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';

    ( $repo, $git ) = scene( 6 => claimed_card( claimed_at => $at ) );
    my $json = run_karr( $repo, qw( delete 6 --yes --json --claim other-agent ) );
    is $json->{exit}, 0, '--json under another name: exit 0' or diag $json->{stderr};
    my $out = eval { json_decode( $json->{stdout} ) } || {};
    $out = $out->[0] if ref $out eq 'ARRAY';
    ok $out->{deleted}, 'deleted';
    is_deeply $out->{expired_claim}, { held_by => 'someone', claimed_at => $at },
        '... with the expired claim in the payload';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
};

subtest 'claim_timeout 0s: the claim on a card that cannot be read never expires' => sub {
    my ( $repo, $git ) = scene( 6 => claimed_card( claimed_at => stamp(7200) ) );
    my $cfg = run_karr( $repo, qw( config set claim_timeout 0s ) );
    is $cfg->{exit}, 0, 'claim_timeout set to 0s' or diag $cfg->{stderr};

    my $r = run_karr( $repo, qw( delete 6 --yes ) );
    is $r->{exit}, 1, 'exit 1' or diag $r->{stderr};
    is $r->{stderr}, refusal(qw( delete 6 --yes )), 'the usual refusal';
    is_deeply task_ids($git), [ 1 .. 6 ], 'the ref stands';
};

# A claim with no stamp to measure is held: "not expired" is what the claim
# rule answers for every card whose claimed_at is missing or is no timestamp.
for my $case (
    [ 'no claimed_at',               undef ],
    [ 'a claimed_at that is no time', 'yesterday, roughly' ],
    )
{
    my ( $name, $at ) = @$case;
    subtest "a claim with $name is held" => sub {
        my ( $repo, $git ) = scene( 6 => claimed_card( claimed_at => $at ) );
        my $oid = oid_of( $git, 6 );

        my $r = run_karr( $repo, qw( delete 6 --yes ) );
        is $r->{exit}, 1, 'exit 1' or diag $r->{stderr};
        is $r->{stderr}, refusal(qw( delete 6 --yes )), 'the usual refusal';
        is oid_of( $git, 6 ), $oid, 'the ref is where it was';

        my $own = run_karr( $repo, qw( delete 6 --yes --claim someone ) );
        is $own->{exit}, 0, 'the holder deletes it' or diag $own->{stderr};
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

# The release is left out only where it cannot work: a card that reads is
# refused in the words it always was.
subtest 'the refusal for a card that can be read still offers the release' => sub {
    my ( $repo, $git ) = scene();
    $git->save_task_ref( App::karr::Task->new( id => 5, title => 'Five', status => 'todo',
        claimed_by => 'someone', claimed_at => stamp() ) );

    my $r = run_karr( $repo, qw( delete 5 --yes ) );
    is $r->{exit}, 1, 'exit 1' or diag $r->{stderr};
    is $r->{stderr},
        "Task 5 is claimed by someone:\n  karr edit 5 --release\n"
        . "  karr delete 5 --yes --claim someone\n1 of 1 ids failed\n",
        'the release first, then the command that would have worked';
    is_deeply task_ids($git), [ 1 .. 5 ], 'the ref stands';
};

# A claimed_by that is no plain value names no holder anybody could pass as
# --claim, and no command can release a card it cannot read: it is no claim
# that can be read, and the card is deleted like an unclaimed one.
for my $case (
    [ 'a list, with a stamp',      'claimed_by: [a, b]',  'claimed_at: ' . stamp() ],
    [ 'a list, with no stamp',     'claimed_by: [a, b]' ],
    [ 'a mapping, with a stamp',   'claimed_by: {a: 1}',  'claimed_at: ' . stamp() ],
    [ 'a mapping, with no stamp',  'claimed_by: {a: 1}' ],
    )
{
    my ( $name, @lines ) = @$case;
    subtest "a claimed_by that is $name, is no claim: delete removes the card" => sub {
        my ( $repo, $git ) = scene( 6 => invalid_card( 'status: todo', @lines ) );

        my $r = run_karr( $repo, qw( delete 6 --yes ) );
        is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
        is $r->{stdout}, "Deleted task 6: (unreadable card)\n", 'the usual outcome line';
        is $r->{stderr}, '', 'nothing on STDERR';
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

# The fields beside the holder are read only where they are plain values. A
# status that is none is no terminal status, a stamp that is none measures
# nothing, and the claim of a holder that can be read holds in both cases --
# in one line, like every other refusal.
for my $case (
    [ 'a status that is a list',          [ 'status: [x]',    'claimed_by: someone', 'claimed_at: ' . stamp() ] ],
    [ 'a status that is a mapping',       [ 'status: {a: 1}', 'claimed_by: someone', 'claimed_at: ' . stamp() ] ],
    [ 'a status the board does not know', [ 'status: nowhere', 'claimed_by: someone', 'claimed_at: ' . stamp() ] ],
    [ 'a claimed_at that is a list',      [ 'status: todo',   'claimed_by: someone', 'claimed_at: [1]' ] ],
    [ 'a claimed_at that is a mapping',   [ 'status: todo',   'claimed_by: someone', 'claimed_at: {a: 1}' ] ],
    )
{
    my ( $name, $lines ) = @$case;
    subtest "a claim beside $name is held" => sub {
        my ( $repo, $git ) = scene( 6 => invalid_card(@$lines) );
        my $oid = oid_of( $git, 6 );

        my $r = run_karr( $repo, qw( delete 6 --yes --claim other-agent ) );
        is $r->{exit}, 1, 'exit 1 under another name' or diag $r->{stderr};
        is $r->{stderr}, refusal(qw( delete 6 --yes )), 'the refusal, and nothing else';
        is $r->{stdout}, '', 'nothing on STDOUT';
        is oid_of( $git, 6 ), $oid, 'the ref is where it was';

        my $own = run_karr( $repo, qw( delete 6 --yes --claim someone ) );
        is $own->{exit}, 0, 'the holder deletes it' or diag $own->{stderr};
        is $own->{stderr}, '', '... with nothing on STDERR';
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

subtest 'a claim on a finished card that cannot be read guards nothing' => sub {
    my ( $repo, $git ) = scene( 6 => claimed_card( status => 'done' ) );

    my $r = run_karr( $repo, qw( delete 6 --yes ) );
    is $r->{exit}, 0, 'exit 0, as on any card in a terminal status' or diag $r->{stderr};
    is $r->{stderr}, '', 'nothing on STDERR';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
};

for my $case (
    [ 'no claimed_by',       invalid_card('status: todo') ],
    [ 'an empty claimed_by', invalid_card( 'status: todo', 'claimed_by: ""', 'claimed_at: ' . stamp() ) ],
    )
{
    my ( $name, $payload ) = @$case;
    subtest "a frontmatter that reads, with $name: delete removes the card" => sub {
        my ( $repo, $git ) = scene( 6 => $payload );

        my $r = run_karr( $repo, qw( delete 6 --yes ) );
        is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
        is $r->{stdout}, "Deleted task 6: (unreadable card)\n", 'the usual outcome line';
        is $r->{stderr}, '', 'nothing on STDERR';
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

# No claim is guessed out of text that is no frontmatter mapping.
for my $case (
    [ 'YAML that does not parse', $BROKEN_YAML ],
    [ 'no frontmatter block',     "claimed_by: someone\nclaimed_at: " . stamp() . "\n" ],
    [ 'a frontmatter that is a list',
      "---\n- claimed_by: someone\n- claimed_at: " . stamp() . "\n---\n" ],
    [ 'a frontmatter that is one value', "---\nclaimed_by someone\n---\n" ],
    )
{
    my ( $name, $payload ) = @$case;
    subtest "$name naming a claim in its text: delete removes the card" => sub {
        my ( $repo, $git ) = scene( 6 => $payload );
        like $payload, qr/claimed_by/, 'the raw text says claimed_by';

        my $r = run_karr( $repo, qw( delete 6 --yes ) );
        is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
        is $r->{stdout}, "Deleted task 6: (unreadable card)\n", 'the usual outcome line';
        is $r->{stderr}, '', 'nothing on STDERR';
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

# The check that counts is the one under the guard: it is applied to the
# revision whose object id the delete then names, so a claim that lands after
# the command's first look at the card is not deleted with it.
subtest 'the guarded delete applies the claim rule itself' => sub {
    my ( $repo, $git ) = scene( 6 => claimed_card() );
    my $fresh = App::karr::Git->new( dir => $repo );
    my $store = App::karr::BoardStore->new( git => $fresh );
    my $cmd   = App::karr::Cmd::Delete->new( store => $store, yes => 1 );

    my $died = do { local $@; eval { $cmd->delete_task_guarded( 6, undef ); 1 } ? '' : "$@" };
    like $died, qr/\ATask 6 is claimed by someone\b/, 'refused with no claimant'
        or diag "got: $died";
    unlike $died, qr/--release/, '... offering no release of a card edit cannot read';
    $died = do { local $@;
        eval { $cmd->delete_task_guarded( 6, 'other-agent' ); 1 } ? '' : "$@" };
    like $died, qr/\ATask 6 is claimed by someone\b/, 'refused under another name';
    is_deeply task_ids($git), [ 1 .. 6 ], 'the ref stands';

    my @gone = $cmd->delete_task_guarded( 6, 'someone' );
    is_deeply \@gone, [undef], 'the holder deletes it, and no task is handed back';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
};

subtest 'Task: the claim fields of a document that is no task' => sub {
    my $at      = stamp();
    my $payload = claimed_card( claimed_at => $at, status => 'review' );
    ok !eval { App::karr::Task->from_string( $payload, ref_id => 6 ); 1 },
        'the document is no task';

    my $claim = App::karr::Task->for_claim_check( $payload, ref_id => 6 );
    ok $claim, 'its frontmatter reads' or return;
    is $claim->id,         6,         'the id is the ref id';
    is $claim->claimed_by, 'someone', 'the holder is the one the frontmatter names';
    is $claim->claimed_at, $at,       '... with its stamp';
    is $claim->status,     'review',  '... and the status the card is in';
    is_deeply $claim->tags, [], 'the field that made it no task is not taken over';

    my $free = App::karr::Task->for_claim_check( invalid_card('claimed_by: ""'), ref_id => 6 );
    ok $free && !$free->has_claimed_by, 'an empty claimed_by is no claim, as on every card';

    my $list = App::karr::Task->for_claim_check(
        invalid_card( 'status: [done]', 'claimed_by: [a, b]', 'claimed_at: [1]' ), ref_id => 6 );
    ok $list, 'a frontmatter whose claim fields are lists still reads' or return;
    ok !$list->has_claimed_by, '... a claimed_by that is a list is no claim';
    ok !$list->has_claimed_at, '... a claimed_at that is a list is no stamp';
    is $list->status, 'backlog', '... and a status that is a list is the class default';

    # Whatever goes wrong on the way is "no claim to read", never an exception:
    # this runs inside the command that removes the broken card.
    {
        no warnings 'redefine';
        local *App::karr::Task::new = sub { die "the constructor refuses\n" };
        my @got = eval { App::karr::Task->for_claim_check( $payload, ref_id => 6 ) };
        is $@, '', 'a constructor that throws does not get out';
        is_deeply \@got, [], '... and leaves no claim to read';
    }

    for my $case ( [ 'broken YAML', $BROKEN_YAML ], [ 'no frontmatter', $NO_FRONTMATTER ],
        [ 'a list', "---\n- claimed_by: someone\n---\n" ] )
    {
        is_deeply [ App::karr::Task->for_claim_check( $case->[1], ref_id => 6 ) ], [],
            "$case->[0]: nothing to read, and nothing is returned";
    }
};

# ---- a frontmatter with CRLF line endings ------------------------------------
#
# A card edited by hand under Windows, or written by another tool, ends its lines
# in CRLF. Until k502 the card parser did not take that for a frontmatter block,
# so every such card was one that cannot be read -- and was "nothing readable" to
# the claim check too: any agent could delete it past a fresh claim. Since k502
# the parser reads CRLF, and the claim check reads a frontmatter through the
# parser (t/502-card-crlf-bom.t pins the set for both). What stays this file's
# business is the card that cannot be read for another reason and is written in
# CRLF: the claim check reads its lines whatever they end in.

my $NOT_A_LIST = "Task 6 cannot be read (refs/karr/tasks/6/data): "
    . "Frontmatter field 'tags' must be a list, not a single value\n";

# A card that is no task for the single value in its tags, as invalid_card's
# are. %opt: head and body are the line ending of the frontmatter and of the
# body, no_body leaves the card ending at its delimiter, valid leaves the tags
# out -- the card then reads.
sub crlf_card {
    my (%opt) = @_;
    my $head = $opt{head} // "\r\n";
    my $body = $opt{body} // "\r\n";
    my @fm   = (
        'id: 6', 'title: Written under Windows',
        'status: ' . ( $opt{status} // 'todo' ), 'priority: medium',
        ( $opt{unclaimed} ? () : (
            'claimed_by: someone', 'claimed_at: ' . ( $opt{claimed_at} // stamp() ) ) ),
        ( $opt{valid} ? () : 'tags: urgent' ),
    );
    return join '', map( {"$_$head"} '---', @fm, '---' ),
        ( $opt{no_body} ? () : map { "$_$body" } '', 'A card.', 'Second line.' );
}

subtest 'a CRLF card with a single value in its tags is one no command can read' => sub {
    my $payload = crlf_card();
    my ( $repo, $git ) = scene( 6 => $payload );
    ( my $chomped = $payload ) =~ s/\n\z//;
    is stored( $git, 6 ), $chomped, 'the CRs are in the ref';

    for my $argv ( [qw( show 6 )], [qw( list --compact )] ) {
        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 1, "@$argv exits 1" or diag $r->{stderr};
        is $r->{stderr}, $NOT_A_LIST, '... for its tags: the CRLF is read (k502)';
        is $r->{stdout}, '', '... and nothing on STDOUT';
    }
    ok !eval { App::karr::Task->from_string( $payload, ref_id => 6 ); 1 },
        'the card parser itself refuses it';
    ok eval { App::karr::Task->from_string( crlf_card( valid => 1 ), ref_id => 6 ); 1 },
        '... and reads the same card without those tags (k502)';
};

for my $case (
    [ 'CRLF throughout',                       {} ],
    [ 'CRLF frontmatter and an LF body',       { body    => "\n" } ],
    [ 'CRLF frontmatter ending the document',  { no_body => 1 } ],
    )
{
    my ( $name, $shape ) = @$case;
    subtest "$name: the claim holds" => sub {
        my $at = stamp();
        my ( $repo, $git ) = scene( 6 => crlf_card( %$shape, claimed_at => $at ) );
        my ( $before, $oid ) = ( stored( $git, 6 ), oid_of( $git, 6 ) );

        for my $claim ( [], [qw( --claim other-agent )] ) {
            my $r = run_karr( $repo, qw( delete 6 --yes ), @$claim );
            is $r->{exit}, 1, "delete 6 --yes @$claim: exit 1" or diag $r->{stderr};
            is $r->{stderr}, refusal(qw( delete 6 --yes )),
                '... the refusal for a card that cannot be read, naming someone';
            is oid_of( $git, 6 ), $oid, '... the ref is where it was';
        }
        is stored( $git, 6 ), $before, 'the card is as it was';

        my $claim = App::karr::Task->for_claim_check( $before, ref_id => 6 );
        ok $claim, 'the frontmatter reads for the claim check' or return;
        is $claim->claimed_by, 'someone', '... with no CR on the holder';
        is $claim->claimed_at, $at,       '... nor on the stamp';
        is $claim->status,     'todo',    '... nor on the status';

        my $own = run_karr( $repo, qw( delete 6 --yes --claim someone ) );
        is $own->{exit}, 0, 'the holder deletes it' or diag $own->{stderr};
        is $own->{stderr}, '', '... with nothing on STDERR';
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

# A card that is a task reads in every mix of the two line endings (all of them
# in t/502-card-crlf-bom.t); this one read before k502 too. It gets the claim
# rule as every readable card does, release offered and all.
subtest 'LF frontmatter and a CRLF body: the card reads, and its claim holds' => sub {
    my ( $repo, $git ) = scene( 6 => crlf_card( head => "\n", valid => 1 ) );

    my $show = run_karr( $repo, qw( show 6 ) );
    is $show->{exit}, 0, 'show 6 exits 0' or diag $show->{stderr};
    my $r = run_karr( $repo, qw( delete 6 --yes --claim other-agent ) );
    is $r->{exit}, 1, 'exit 1 under another name' or diag $r->{stderr};
    like $r->{stderr}, qr/\ATask 6 is claimed by someone:\n/, '... naming someone';
    is_deeply task_ids($git), [ 1 .. 6 ], 'the ref stands';

    my $own = run_karr( $repo, qw( delete 6 --yes --claim someone ) );
    is $own->{exit}, 0, 'the holder deletes it' or diag $own->{stderr};
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
};

subtest 'an expired claim on a CRLF card blocks nobody' => sub {
    my $at = stamp(7200);
    my ( $repo, $git ) = scene( 6 => crlf_card( claimed_at => $at ) );

    my $r = run_karr( $repo, qw( delete 6 --yes --claim other-agent ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    is $r->{stderr},
        "Warning: task 6: overriding the expired claim held by someone (claimed $at)\n",
        'and the override is said, as on any card';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
};

for my $case (
    [ 'a CRLF card in status done',      { status    => 'done' } ],
    [ 'a CRLF card without claimed_by',  { unclaimed => 1 } ],
    )
{
    my ( $name, $shape ) = @$case;
    subtest "$name: delete removes it" => sub {
        my ( $repo, $git ) = scene( 6 => crlf_card(%$shape) );

        my $r = run_karr( $repo, qw( delete 6 --yes ) );
        is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
        is $r->{stdout}, "Deleted task 6: (unreadable card)\n", 'the usual outcome line';
        is $r->{stderr}, '', 'nothing on STDERR';
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

# ---- a UTF-8 byte order mark in front of the frontmatter ---------------------
#
# Some editors put one in front of everything they save. Until k502 the parser
# looked for `---` at the very start, so the card could not be read, and the
# claim check saw no frontmatter either. Both read past one mark now; the cards
# here cannot be read for the single value in their tags.

my $BOM = "\xEF\xBB\xBF";

sub git_out {
    my (@args) = @_;
    open my $fh, '-|', 'git', @args or die "git @args: $!";
    my $out = do { local $/; <$fh> };
    close $fh or die "git @args failed";
    chomp $out;
    return $out;
}

# Puts these bytes at ref 6 with git itself, past every layer of karr.
sub plant_bytes {
    my ( $repo, $bytes ) = @_;
    my $dir = tempdir( CLEANUP => 1 );
    open my $fh, '>:raw', "$dir/data" or die "$dir/data: $!";
    print {$fh} $bytes;
    close $fh or die "$dir/data: $!";

    local $ENV{GIT_INDEX_FILE} = "$dir/index";
    my $blob = git_out( '-C', $repo, 'hash-object', '-w', '--no-filters', "$dir/data" );
    git_out( '-C', $repo, 'update-index', '--add', '--cacheinfo', "100644,$blob,data" );
    my $tree   = git_out( '-C', $repo, 'write-tree' );
    my $commit = git_out( '-C', $repo, 'commit-tree', '-m', 'planted', $tree );
    git_out( '-C', $repo, 'update-ref', data_ref(6), $commit );
    return;
}

sub bom_scene {
    my ($bytes) = @_;
    my ( $repo, $git ) = scene();
    plant_bytes( $repo, $bytes );
    return ( $repo, $git );
}

sub lf_card { return crlf_card( head => "\n", body => "\n", @_ ) }

subtest 'a card with a BOM and a single value in its tags is one no command can read' => sub {
    my ( $repo, $git ) = bom_scene( $BOM . lf_card() );
    like stored( $git, 6 ), qr/\A\x{FEFF}---\n/, 'a UTF-8 card reads as U+FEFF in front';

    my $r = run_karr( $repo, qw( show 6 ) );
    is $r->{exit}, 1, 'show 6 exits 1' or diag $r->{stderr};
    is $r->{stderr}, $NOT_A_LIST, '... for its tags: the mark is read past (k502)';
};

# The last shape: a blob that is no valid UTF-8 is handed through as its bytes,
# so there the mark is three of them and no U+FEFF.
for my $case (
    [ 'a BOM',                             sub { lf_card(@_) } ],
    [ 'a BOM and CRLF',                    sub { crlf_card(@_) } ],
    [ 'a BOM and a byte that is no UTF-8', sub { lf_card(@_) . "caf\xE9\n" } ],
    )
{
    my ( $name, $card ) = @$case;
    subtest "$name: the claim holds" => sub {
        my $at = stamp();
        my ( $repo, $git ) = bom_scene( $BOM . $card->( claimed_at => $at ) );
        my $oid = oid_of( $git, 6 );

        for my $claim ( [], [qw( --claim other-agent )] ) {
            my $r = run_karr( $repo, qw( delete 6 --yes ), @$claim );
            is $r->{exit}, 1, "delete 6 --yes @$claim: exit 1" or diag $r->{stderr};
            is $r->{stderr}, refusal(qw( delete 6 --yes )),
                '... the refusal for a card that cannot be read, naming someone';
            is oid_of( $git, 6 ), $oid, '... the ref is where it was';
        }

        my $own = run_karr( $repo, qw( delete 6 --yes --claim someone ) );
        is $own->{exit}, 0, 'the holder deletes it' or diag $own->{stderr};
        is $own->{stderr}, '', '... with nothing on STDERR';
        is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
    };
}

subtest 'a card with a BOM and no claim: delete removes it' => sub {
    my ( $repo, $git ) = bom_scene( $BOM . lf_card( unclaimed => 1 ) );

    my $r = run_karr( $repo, qw( delete 6 --yes ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    is $r->{stdout}, "Deleted task 6: (unreadable card)\n", 'the usual outcome line';
    is $r->{stderr}, '', 'nothing on STDERR';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 6 is gone';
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
