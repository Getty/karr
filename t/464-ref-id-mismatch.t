#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestGit qw( require_git_c );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr qw( run_karr );
require_git_c();

use File::Temp qw( tempdir );
use App::karr::Git;
use App::karr::BoardStore;
use App::karr::Encoding qw( json_decode );
use App::karr::Task;

# Ticket k464: the ref a card was loaded from is its identity. A card at
# refs/karr/tasks/7/data is card 7 for every command, whatever `id:` its
# frontmatter carries -- such a card arrives through `restore` of a hand-edited
# backup, git plumbing or another client. karr took the id from the frontmatter
# instead, so `delete 7 --yes` on the board below deleted the healthy card 2 and
# left ref 7 standing, `list` showed two rows numbered 2, and `edit 7` gave up
# after five seconds of writing ref 2 against ref 7's object id.
#
# The mismatch is named once per command on STDERR, with both ids; no output
# format changes.

my $IMPOSTOR = 'impostor at ref 7';
my $NAMED    = qr{^karr: refs/karr/tasks/7/data carries id 2 in its frontmatter; it is card 7\b.*$}m;

sub data_ref { return 'refs/karr/tasks/' . $_[0] . '/data' }

# Cards 1..5 and, at ref 7, a card whose frontmatter says `id: 2`.
sub scene {
    my (%impostor) = @_;
    my $repo = tempdir( CLEANUP => 1 );
    for my $args ( [ 'init', '-q', $repo ],
        [ '-C', $repo, 'config', 'user.email', 'test@example.com' ],
        [ '-C', $repo, 'config', 'user.name',  'Test User' ] )
    {
        system( 'git', @$args ) == 0 or die "git @$args";
    }
    my $init = run_karr( $repo, 'init', '--name', 'Mismatch Board' );
    is $init->{exit}, 0, 'karr init' or diag $init->{stderr};

    my $git = App::karr::Git->new( dir => $repo );
    my @titles = qw( One Two Three Four Five );
    $git->save_task_ref( App::karr::Task->new( id => $_, title => $titles[ $_ - 1 ] ) )
        for 1 .. 5;
    $git->write_ref( data_ref(7),
        App::karr::Task->new( id => 2, title => $IMPOSTOR, %impostor )->to_markdown );
    return ( $repo, $git );
}

sub task_ids {
    my ($git) = @_;
    return [ App::karr::Git->new( dir => $git->dir->stringify )->list_task_refs ];
}

# The card at a ref as it is stored, untouched by any id rule.
sub stored {
    my ( $git, $id ) = @_;
    return App::karr::Git->new( dir => $git->dir->stringify )->read_ref( data_ref($id) );
}

sub named_once {
    my ( $r, $what ) = @_;
    my @lines = grep { /frontmatter/ } split /\n/, $r->{stderr};
    is scalar @lines, 1, "$what: the mismatch is named on STDERR, once"
        or diag $r->{stderr};
    like $r->{stderr}, $NAMED, '... with the ref id and the frontmatter id';
    return;
}

# On the raw text: a decoded "7" and 7 compare equal in Perl.
sub id_is_a_number {
    my ( $r, $what ) = @_;
    like $r->{stdout}, qr/"id"\s*:\s*7(?![0-9"])/, "$what: id 7 is a JSON number"
        or diag $r->{stdout};
    return;
}

sub card_two_untouched {
    my ( $git, $before ) = @_;
    is stored( $git, 2 ), $before, 'card 2 is exactly as it was';
    return;
}

subtest 'delete 7 --yes removes ref 7 and leaves card 2' => sub {
    my ( $repo, $git ) = scene();
    my $two = stored( $git, 2 );

    my $r = run_karr( $repo, qw( delete 7 --yes ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    like $r->{stdout}, qr/^Deleted task 7: \Q$IMPOSTOR\E$/m, 'the message names card 7';
    is_deeply task_ids($git), [ 1 .. 5 ], 'ref 7 is gone, cards 1..5 stand';
    card_two_untouched( $git, $two );
    named_once( $r, 'delete' );
};

subtest 'delete 7 --yes --json reports id 7' => sub {
    my ( $repo, $git ) = scene();
    my $r = run_karr( $repo, qw( delete 7 --yes --json ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    my $out = json_decode( $r->{stdout} );
    $out = $out->[0] if ref $out eq 'ARRAY';
    is $out->{id}, 7, 'the payload says 7';
    id_is_a_number( $r, 'delete 7 --json' );
    is_deeply task_ids($git), [ 1 .. 5 ], 'and ref 7 is the one that went';
};

subtest 'a card with no id key: --json ids are numbers' => sub {
    my ( $repo, $git ) = scene();
    $git->write_ref( data_ref(7), "---\ntitle: No id here\nstatus: backlog\n---\n" );

    for my $argv (
        [qw( show 7 --json )],      [qw( list --json )],
        [qw( move 7 todo --json )], [qw( edit 7 -a note --json )],
        [qw( archive 7 --json )],   [qw( delete 7 --yes --json )],
        )
    {
        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 0, "@$argv exits 0" or diag $r->{stderr};
        id_is_a_number( $r, "@$argv" );
    }
};

subtest 'list shows one row 2 and one row 7' => sub {
    my ( $repo, $git ) = scene();

    my $r = run_karr( $repo, qw( list --compact ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    my @two = grep { /^#2\s/ } split /\n/, $r->{stdout};
    is scalar @two, 1, 'one row numbered 2' or diag $r->{stdout};
    like $two[0], qr/ Two$/, '... the healthy card';
    like $r->{stdout}, qr/^#7\s.* \Q$IMPOSTOR\E$/m, 'the card at ref 7 is row 7';
    unlike $r->{stdout}, qr/frontmatter/, 'STDOUT carries no new line';
    named_once( $r, 'list --compact' );

    my $j = run_karr( $repo, qw( list --json ) );
    is $j->{exit}, 0, 'list --json exits 0' or diag $j->{stderr};
    my %by_title = map { $_->{title} => $_ } @{ json_decode( $j->{stdout} ) };
    is $by_title{$IMPOSTOR}{id}, 7, 'list --json gives it id 7';
    is $by_title{Two}{id},       2, '... and card 2 its own';
    is_deeply [ sort keys %{ $by_title{$IMPOSTOR} } ], [ sort keys %{ $by_title{Two} } ],
        'with the keys every other card has';
    id_is_a_number( $j, 'list --json' );
    named_once( $j, 'list --json' );
};

subtest 'show 7 and show 2 each show their own card' => sub {
    my ( $repo, $git ) = scene();

    my $seven = run_karr( $repo, qw( show 7 ) );
    is $seven->{exit}, 0, 'show 7 exits 0' or diag $seven->{stderr};
    like $seven->{stdout}, qr/^Task #7: \Q$IMPOSTOR\E$/m, 'show 7 is the card at ref 7';
    named_once( $seven, 'show 7' );

    my $json = run_karr( $repo, qw( show 7 --json ) );
    is $json->{exit}, 0, 'show 7 --json exits 0' or diag $json->{stderr};
    id_is_a_number( $json, 'show 7 --json' );

    my $two = run_karr( $repo, qw( show 2 ) );
    is $two->{exit}, 0, 'show 2 exits 0' or diag $two->{stderr};
    like $two->{stdout}, qr/^Task #2: Two$/m, 'show 2 is card 2';
    unlike $two->{stderr}, qr/frontmatter/, 'and says nothing about a card it did not read';
};

subtest 'edit 7 -a note writes ref 7' => sub {
    my ( $repo, $git ) = scene();
    my $two = stored( $git, 2 );

    my $started = time;
    my $r = run_karr( $repo, qw( edit 7 -a note ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    unlike $r->{stderr}, qr/gave up/, 'no retrying against another ref';
    cmp_ok time - $started, '<', 5, 'and no five seconds of it';
    like stored( $git, 7 ), qr/^note$/m, 'the note is on the card at ref 7';
    like stored( $git, 7 ), qr/^title: \Q$IMPOSTOR\E$/m, '... which is still that card';
    card_two_untouched( $git, $two );
    is_deeply task_ids($git), [ 1 .. 5, 7 ], 'no ref came or went';
    named_once( $r, 'edit' );
};

# move, archive and handoff go through the same guarded update as edit
# (App::karr::Role::TaskMutation/update_task_guarded).
for my $case (
    [ 'move 7 todo',  [qw( move 7 todo )],                     qr/^status: todo$/m ],
    [ 'archive 7',    [qw( archive 7 )],                       qr/^status: archived$/m ],
    [ 'handoff 7',    [qw( handoff 7 --claim agent-a --note over )], qr/^status: review$/m,
      status => 'in-progress', claimed_by => 'agent-a', claimed_at => '2099-01-01T00:00:00Z' ],
    )
{
    my ( $name, $argv, $expect, %impostor ) = @$case;
    subtest "$name writes ref 7" => sub {
        my ( $repo, $git ) = scene(%impostor);
        my $two = stored( $git, 2 );

        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
        like stored( $git, 7 ), $expect, 'ref 7 carries the change';
        card_two_untouched( $git, $two );
        named_once( $r, $name );
    };
}

# The write commands build their own --json payload around the task's id.
for my $argv (
    [qw( move 7 todo --json )], [qw( edit 7 -a note --json )],
    [qw( archive 7 --json )],
    )
{
    subtest "@$argv reports id 7 as a number" => sub {
        my ( $repo, $git ) = scene();
        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
        id_is_a_number( $r, "@$argv" );
    };
}

# pick reads the card it claims through its own door
# (App::karr::BoardStore/find_task_with_oid).
subtest 'pick claims the card at ref 7 on ref 7' => sub {
    my ( $repo, $git ) = scene( status => 'todo', priority => 'critical' );
    my $two = stored( $git, 2 );

    my $r = run_karr( $repo, qw( pick --claim agent-a ) );
    is $r->{exit}, 0, 'exit 0' or diag $r->{stderr};
    like $r->{stdout}, qr/\b7\b.*\Q$IMPOSTOR\E/, 'it names card 7';
    like stored( $git, 7 ), qr/^claimed_by: agent-a$/m, 'the claim is on ref 7';
    card_two_untouched( $git, $two );
    named_once( $r, 'pick' );
};

subtest 'the loaders hand out the ref id' => sub {
    my ( $repo, $git ) = scene();
    local $SIG{__WARN__} = sub { };

    is $git->load_task_ref(7)->id, 7, 'load_task_ref(7) is card 7';
    is $git->load_task_ref(2)->title, 'Two', 'load_task_ref(2) is card 2';
    my $store = App::karr::BoardStore->new( git => $git );
    is_deeply [ map { $_->id + 0 } $store->load_tasks ], [ 1 .. 5, 7 ],
        'load_tasks hands out one card per ref, under its ref id';
};

subtest 'Task: the ref id is the id, the payload keeps what it says' => sub {
    my $payload = "---\nid: 2\ntitle: T\nstatus: backlog\n---\n";

    my $plain = App::karr::Task->from_string($payload);
    is $plain->id, 2, 'without a ref the frontmatter id is the id, as before';
    ok !$plain->has_frontmatter_id, '... and nothing is recorded';

    my $same = App::karr::Task->from_string( $payload, ref_id => 2 );
    is $same->id, 2, 'a ref id that agrees changes nothing';
    ok !$same->has_frontmatter_id, '... and nothing is recorded';

    my $other = App::karr::Task->from_string( $payload, ref_id => 7 );
    is $other->id, 7, 'a ref id that differs is the id';
    is $other->frontmatter_id, 2, 'the frontmatter id is kept beside it';
    is $other->to_json_hash->{id}, 7, 'JSON carries the ref id';
    ok !exists $other->to_json_hash->{frontmatter_id}, '... and no new key';
    is $other->filename, '007-t.md', 'the file name follows the ref id';

    # Not a decision: whether a write should rewrite the payload's id to the ref
    # id is open (k464). This pins that the code does not do it by accident.
    like $other->to_markdown, qr/^id: 2$/m, 'a write leaves the id in the payload as it was';
};

done_testing;
