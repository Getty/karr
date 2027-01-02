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

use Encode qw( encode_utf8 decode );
use File::Temp ();
use JSON::MaybeXS qw( decode_json );
use Path::Tiny qw( path );
use YAML::XS ();
use TestDenied qw( new_scene run pushes reset_log race_in_next_push raced );
use App::karr::BoardStore;
use App::karr::Git;

# Ticket k419: `karr import DIR --yes` pulls, writes the view over the board
# and pushes. Every card of the view replaces the card on the board, and every
# card the view lacks is deleted -- and because of the pull right before, that
# is what other clones published since the view was written:
#
#   clone A   create "first card", materialize the view
#   clone B   create "card from clone B" (2), edit 1 --body "B wrote this body"
#   clone A   import the view --yes
#               -> "Imported 1 task(s) from ... into refs/karr/*", exit 0
#
# The origin then held card 1 alone, with A's old body, and neither the output
# nor `karr log` in either clone said that a card was deleted and another one
# written over. Import names both now, and logs both.
#
# What it does with such a view is the same as before: nothing here is refused.

my $DELETED  = 'Deleted: task ';
my $REPLACED = 'Replaced with different content: task ';

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

sub clone_b {
    my ($s) = @_;
    my $b = "$s->{work}/b";
    system("git clone -q '$s->{origin}' '$b' 2>/dev/null");
    system( 'git', '-C', $b, 'config', 'user.email', 'b@karr.test' );
    system( 'git', '-C', $b, 'config', 'user.name',  'agent-b' );
    is run( { clone => $b }, 'sync' )->{exit}, 0, 'clone B has the board';
    return { clone => $b };
}

sub view_of {
    my ($s) = @_;
    my $view = path("$s->{work}/view");
    is run( $s, 'materialize', "$view" )->{exit}, 0, 'the view is written';
    return $view;
}

sub card_file {
    my ( $view, $id ) = @_;
    my ($file) = $view->child('tasks')->children( qr/\A0*\Q$id\E-.*\.md\z/ );
    return $file;
}

# What the command itself says on STDERR. The lasting warning about changes not
# yet on the remote (k333) follows every command of such a clone and is not it.
sub stderr_lines {
    return [ grep { length && !/\Akarr: changes (?:still not|that may not be) on the remote / }
        split /\n/, $_[0]{stderr} ];
}

# The activity log as `karr log --json` of that clone reads it.
sub log_of {
    my ($s) = @_;
    my $r = run( $s, qw( log --json --last 1000 ) );
    is $r->{exit}, 0, 'karr log' or diag $r->{stderr};
    return @{ decode_json( $r->{stdout} ) };
}

# The entries an import left: [ action, task id ], in the order of the log.
sub import_entries {
    return [ map { [ $_->{action}, $_->{task_id} ] }
        grep { ( $_->{detail} // '' ) eq 'import' } @_ ];
}

# The card's scene up to the import: B deleted nothing and wrote nothing over,
# A's view is simply older than the board.
sub stale_view_scene {
    my $s    = new_scene( seed => 1 );
    my $view = view_of($s);
    my $b    = clone_b($s);
    is run( $b, 'create', 'card from clone B' )->{exit}, 0, 'B creates card 2';
    is run( $b, qw( edit 1 --body ), 'B wrote this body' )->{exit}, 0, 'B writes the body of card 1';
    is_deeply [ git_at( $s->{origin} )->list_task_refs ], [ 1, 2 ], 'both are on the origin';
    return ( $s, $view, $b );
}

sub the_origin_lost_them {
    my ($s) = @_;
    my $origin = git_at( $s->{origin} );
    is_deeply [ $origin->list_task_refs ], [1], 'the origin holds card 1 alone';
    unlike $origin->read_ref('refs/karr/tasks/1/data'), qr/B wrote this body/,
        'with the body of the view';
    return;
}

subtest 'a view older than the board: the deleted and the replaced card are named' => sub {
    my ( $s, $view, $b ) = stale_view_scene();

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is $r->{stdout}, '', 'nothing on STDOUT';
    my $said = stderr_lines($r);
    like $said->[0], qr{\AImported 1 task\(s\) from \Q$view\E into refs/karr/\*\z},
        'the count comes first, as it was';
    is_deeply [ @$said[ 1 .. $#$said ] ], [ $DELETED . '2', $REPLACED . '1' ],
        'then the card it deleted and the card it replaced';
    the_origin_lost_them($s);

    my @log = log_of($s);
    is_deeply import_entries(@log), [ [ delete => 2 ], [ edit => 1 ] ],
        'clone A logs a delete of card 2 and an edit of card 1';
    is_deeply [ map { $_->{agent} } grep { ( $_->{detail} // '' ) eq 'import' } @log ],
        [ 'agent-a', 'agent-a' ], 'under the name of who imported';

    is run( $b, 'sync' )->{exit}, 0, 'clone B syncs';
    like run( $b, qw( show 2 ) )->{stderr}, qr/Task 2 not found on this board/,
        'and its card is gone';
    is_deeply import_entries( log_of($b) ), [ [ delete => 2 ], [ edit => 1 ] ],
        'its log says what happened to both cards';
    my $plain = run( $b, qw( log --last 1000 ) )->{stdout};
    like $plain, qr/^\S+\s+agent-a\s+delete\s+task#2 import$/m, '`karr log` shows the delete';
    like $plain, qr/^\S+\s+agent-a\s+edit\s+task#1 import$/m,   'and the edit';
};

subtest 'the same under --json: the payload is the array it was, STDERR names the cards' => sub {
    my ( $s, $view, $b ) = stale_view_scene();

    my $r = run( $s, 'import', "$view", qw( --yes --json ) );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    my $tasks = decode_json( $r->{stdout} );
    is ref $tasks, 'ARRAY', 'STDOUT is the array of imported cards';
    is_deeply [ map { $_->{id} } @$tasks ], [1], 'holding card 1';
    is_deeply stderr_lines($r), [ $DELETED . '2', $REPLACED . '1' ],
        'STDERR names the card it deleted and the card it replaced';
    the_origin_lost_them($s);

    is run( $b, 'sync' )->{exit}, 0, 'clone B syncs';
    is_deeply import_entries( log_of($b) ), [ [ delete => 2 ], [ edit => 1 ] ],
        'and the log of clone B holds both';
};

# What the board holds is compared as a card, not as bytes: a round trip that
# changes no card names none, whatever the ref looked like before.
subtest 'a round trip that changes nothing names nothing and logs nothing' => sub {
    my $s = new_scene( seed => 3 );
    is run( $s, qw( edit 1 --add-tag ), encode_utf8("gr\x{fc}n"), '--body',
        encode_utf8("Caf\x{e9} \x{2014} na\x{ef}ve\n\nsecond paragraph") )->{exit}, 0,
        'card 1 gets tags and a body';
    is run( $s, qw( edit 2 --block waiting ) )->{exit}, 0, 'card 2 is blocked';
    is run( $s, qw( archive 3 ) )->{exit},              0, 'card 3 is archived';
    # A card no karr wrote: keys in another order, a quoted title, fields karr
    # does not model, a body ending in blank lines.
    git_at( $s->{clone} )->write_ref( 'refs/karr/tasks/4/data', <<'CARD' );
---
title: "by hand"
id: 4
sprint: 7
draft: true
reviewers: [ada, bob]
status: todo
created: 2026-01-01T00:00:00Z
updated: 2026-01-02T03:04:05Z
---

written by hand


CARD
    is run( $s, 'sync' )->{exit}, 0, 'the board is published';

    my $view   = view_of($s);
    my $before = scalar( my @was = log_of($s) );
    reset_log($s);
    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is_deeply stderr_lines($r), ["Imported 4 task(s) from $view into refs/karr/*"],
        'the count is all it says';
    is scalar( my @now = log_of($s) ), $before, 'and the log has no new entry';

    $r = run( $s, 'import', "$view", qw( --yes --json ) );
    is $r->{exit},   0,  'again under --json';
    is $r->{stderr}, '', 'STDERR stays empty';
};

# A board from 0.402 or earlier holds its frontmatter double-encoded, and the
# view holds it encoded once: other bytes, the same card. The import leaves
# such a ref as it is (k499); `karr repair` is what migrates a legacy board.
subtest 'a legacy-encoded board: another encoding is no other content' => sub {
    my $repo = File::Temp::tempdir( CLEANUP => 1 );
    system( 'git', 'init', '-q', $repo );
    system( 'git', '-C', $repo, 'config', 'user.email', 'a@karr.test' );
    system( 'git', '-C', $repo, 'config', 'user.name',  'agent-a' );
    my $git   = git_at($repo);
    my $title = "Legacy \x{dc}nicode \x{2014} task";
    my %fm    = (
        id       => 1,
        title    => encode_utf8($title),
        status   => 'backlog',
        priority => 'medium',
        class    => 'standard',
        created  => '2026-01-01T00:00:00Z',
        updated  => '2026-01-02T03:04:05Z',
        tags     => [ encode_utf8("gr\x{fc}n") ],
    );
    ( my $yaml = YAML::XS::Dump( \%fm ) ) =~ s/\A---\n//;
    my $doc = "---\n${yaml}---\n\n" . encode_utf8("Body caf\x{e9}") . "\n";
    # write_ref encodes once; the decoded double encoding is what 0.402 left.
    $git->write_ref( 'refs/karr/config',
        decode( 'UTF-8', YAML::XS::Dump( { version => 1, board => { name => 'Legacy' } } ) ) );
    $git->write_ref( 'refs/karr/meta/next-id', "2\n" );
    $git->write_ref( 'refs/karr/tasks/1/data', decode( 'UTF-8', $doc ) );
    ok $git->board_is_legacy_encoded, 'the board is a legacy one';
    is $git->load_task_ref(1)->title, $title, 'and reads right';

    my $view = path( File::Temp::tempdir( CLEANUP => 1 ) )->child('view');
    my $s    = { clone => $repo };
    is run( $s, 'materialize', "$view" )->{exit}, 0, 'it materializes';
    my $was = $git->read_ref('refs/karr/tasks/1/data');
    ( my $in_view = card_file( $view, 1 )->slurp_utf8 ) =~ s/\n\z//;
    isnt $in_view, $was, 'the view holds other bytes than the ref';
    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'and imports back' or diag $r->{stderr};
    is git_at($repo)->read_ref('refs/karr/tasks/1/data'), $was, 'the ref is left as it is';
    ok git_at($repo)->board_is_legacy_encoded, 'and the board is still a legacy one';
    is git_at($repo)->load_task_ref(1)->title, $title, 'that reads right';
    is_deeply stderr_lines($r), ["Imported 1 task(s) from $view into refs/karr/*"],
        'and no card is named';
    is_deeply import_entries( log_of($s) ), [], 'nor logged';
};

subtest 'a ref that holds no readable card counts as replaced' => sub {
    my $s    = new_scene( seed => 2 );
    my $view = view_of($s);
    git_at( $s->{clone} )->write_ref( 'refs/karr/tasks/2/data', "no card here\n" );

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    my $said = stderr_lines($r);
    is_deeply [ @$said[ 1 .. $#$said ] ], [ $REPLACED . '2' ], 'card 2 is named as replaced';
    is_deeply import_entries( log_of($s) ), [ [ edit => 2 ] ], 'and logged';
};

# The answer comes from the write itself: a card another process of this clone
# writes between the read and the write is the card that write replaces. The
# view adds card 1 here -- a card the board holds unchanged is not written at
# all (k499) -- and another writer puts a card 1 of its own there first.
subtest 'a card changed between the read and the write is named as replaced' => sub {
    my $s    = new_scene( seed => 1 );
    my $view = view_of($s);
    my $git  = git_at( $s->{clone} );
    my $card = $git->load_task_ref(1);
    $git->delete_ref('refs/karr/tasks/1/data');

    my $write = \&App::karr::Git::save_task_ref_cas;
    my $calls = 0;
    no warnings 'redefine';
    local *App::karr::Git::save_task_ref_cas = sub {
        my ( $self, $task ) = @_;
        if ( !$calls++ ) {
            $card->title('written in between');
            $self->save_task_ref($card);
        }
        return $write->(@_);
    };
    my $took = App::karr::BoardStore->new( git => $git )->serialize_from("$view");

    is $calls, 2, 'the write that lost is made again';
    is_deeply $took, { deleted => [], replaced => [1] }, 'and card 1 counts as replaced';
    is $git->load_task_ref(1)->title, 'seed 1', 'by the card of the view';
};

# --local-only: the same report and the same log entries, in this clone, and
# they reach the origin with the cards at the next sync. A card the view adds
# is neither deleted nor replaced and is not named.
subtest '--local-only, and a card that is new in the view' => sub {
    my $s    = new_scene( seed => 2 );
    my $view = view_of($s);
    card_file( $view, 1 )->append_utf8("\nthe view says otherwise\n");
    card_file( $view, 2 )->remove;
    $view->child( 'tasks', '003-new-in-the-view.md' )->spew_utf8(<<'CARD');
---
id: 3
title: new in the view
status: backlog
priority: medium
class: standard
created: 2026-01-01T00:00:00Z
updated: 2026-01-01T00:00:00Z
---
CARD
    reset_log($s);

    my $r = run( $s, 'import', "$view", qw( --yes --local-only ) );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is_deeply stderr_lines($r),
        [ "Imported 2 task(s) from $view into refs/karr/*", $DELETED . '2', $REPLACED . '1' ],
        'the deleted and the replaced card are named, the new one is not';
    is_deeply import_entries( log_of($s) ), [ [ delete => 2 ], [ edit => 1 ] ],
        'both are logged here';
    is pushes($s), 0, 'no push is started';
    my $origin = git_at( $s->{origin} );
    is_deeply [ $origin->list_task_refs ], [ 1, 2 ], 'the origin is as it was';

    is run( $s, 'sync' )->{exit}, 0, 'karr sync publishes it';
    is_deeply [ git_at( $s->{origin} )->list_task_refs ], [ 1, 3 ], 'the cards reach the origin';
    my $b = clone_b($s);
    is_deeply import_entries( log_of($b) ), [ [ delete => 2 ], [ edit => 1 ] ],
        'and so do the log entries';
};

# An import whose push lost the race is taken back whole (k322): it names no
# card as deleted or replaced, and no entry about it stays in the log.
subtest 'an import that is taken back names nothing and logs nothing' => sub {
    my $s    = new_scene( seed => 2 );
    my $view = view_of($s);
    card_file( $view, 1 )->append_utf8("\nthe view says otherwise\n");
    card_file( $view, 2 )->remove;
    race_in_next_push( $s, qw( edit 1 -a raced ) );

    my $r = run( $s, 'import', "$view", '--yes' );
    ok raced($s), 'another clone changed card 1 during the push';
    is $r->{exit}, 1, 'the import fails';
    like $r->{stderr}, qr/task 1.* changed on the remote while this command ran/,
        'on the card that changed';
    unlike $r->{stderr}, qr/^(?:Imported|Deleted|Replaced)/m, 'and says nothing of a result';
    is_deeply import_entries( log_of($s) ), [], 'no entry about it stays in this clone';
    is_deeply [ git_at( $s->{origin} )->list_task_refs ], [ 1, 2 ], 'card 2 is still on the origin';
    is_deeply [ git_at( $s->{clone} )->list_task_refs ],  [ 1, 2 ], 'and back in this clone';
};

done_testing;
