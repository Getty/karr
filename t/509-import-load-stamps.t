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

use JSON::MaybeXS qw( decode_json );
use Path::Tiny qw( path );
use Time::Piece ();
use TestDenied qw( new_scene run );
use App::karr::Git;
use App::karr::Task;

# Ticket k509: a card whose frontmatter carries no `created` or no `updated` --
# written by git plumbing or another tool -- gets the time of the load for it
# (the two attribute defaults of App::karr::Task). `karr materialize` loads the
# card and writes that time into the view; `karr import` loads the ref again, a
# moment later, and compared the two:
#
#   karr materialize DIR
#   karr import DIR --yes
#     -> "Replaced with different content: task 2, task 3, task 4, task 5"
#        and an `edit ... import` entry per card in the activity log
#
# although nobody had changed a card. A stamp the stored card does not carry is
# no statement of that card, and is no difference.
#
# The same report came from an id in quotes (card 3 below, `id: "3"`), stamps
# or not: read as text it is written in quotes, and without them once it has
# been used as a number, which naming the view file does.
#
# The clock. The false report needs the two loads to fall into different
# seconds, and the suite has no seam for the time (t/83 and t/371 sleep). This
# file replaces the `gmtime` App::karr::Task imported from Time::Piece by one
# that is a second later at every call, so no two loads ever agree on a stamp
# they made up. It holds for karr run in this process, which is what run() does
# unless KARR_TEST_SUBPROC is set. With it set, karr runs in children on the
# real clock: every assertion here still holds, none needing the ticking clock
# in order to pass (the first subtest loads in this process), but the false
# report shows only where materialize and import happen to load in different
# seconds. The default run is the one that proves it.
my $CLOCK = 1_798_800_000;    # 2027-01-01T10:40:00Z
{
    no warnings 'redefine';
    *App::karr::Task::gmtime = sub { Time::Piece::gmtime( $CLOCK++ ) };
}

my $REPLACED = 'Replaced with different content: task ';

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

# Cards no karr wrote, as the blobs of their refs. Each leaves to the load what
# a load fills in or puts into another form.
my %RAW = (

    # Neither stamp, and no status, priority or class.
    2 => <<'CARD',
---
id: 2
title: no stamps at all
---

written by plumbing
CARD

    # `created` alone; keys in another order, a quoted title and a quoted id.
    3 => <<'CARD',
---
title: "created only"
id: "3"
created: 2026-01-01T00:00:00Z
status: todo
---
CARD

    # `updated` alone; empty lists, empty optional fields, `blocked: false`,
    # fields karr does not model, a body ending in blank lines.
    4 => <<'CARD',
---
updated: 2026-01-02T03:04:05Z
id: 4
title: everything a load fills in
tags:
depends_on: []
assignee: ""
claimed_by: ""
due: ~
blocked: false
block_reason: kept although not blocked
sprint: 7
draft: false
flag: true
---

body ending in blank lines


CARD

    # Neither stamp; the reason in `blocked`, as karr 0.402 wrote it.
    5 => <<'CARD',
---
id: 5
title: legacy blocked
blocked: waiting for the API
priority: high
class: expedite
---
CARD

    # Neither stamp: the card nobody touches in any scene below.
    6 => <<'CARD',
---
id: 6
title: left alone
---
CARD
);

# Card 1 is karr's own, the others are the raw ones above.
sub scene {
    my $s   = new_scene( seed => 1 );
    my $git = git_at( $s->{clone} );
    $git->write_ref( "refs/karr/tasks/$_/data", $RAW{$_} ) for sort keys %RAW;
    is run( $s, 'sync' )->{exit}, 0, 'the board is published';
    return $s;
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

# One line of a view card's frontmatter, replaced or (with no replacement)
# removed.
sub rewrite_line {
    my ( $file, $key, $line ) = @_;
    my $text = $file->slurp_utf8;
    $text =~ s/^\Q$key\E:[^\n]*\n/ defined $line ? "$line\n" : '' /me
        or die "no $key line in $file";
    $file->spew_utf8($text);
    return;
}

subtest 'the clock of this file: no two loads fall into the same second' => sub {
    my $s   = scene();
    my $git = git_at( $s->{clone} );
    my ( $first, $second ) = map { $git->load_task_ref(2) } 1, 2;
    isnt $first->created, $second->created, 'a created the card does not carry differs per load';
    isnt $first->updated, $second->updated, 'and so does its updated';
    is $git->load_task_ref(3)->created, '2026-01-01T00:00:00Z', 'a stamp the card carries is read';
};

subtest 'materialize, then import: cards without created or updated are not named' => sub {
    my $s      = scene();
    my $view   = view_of($s);
    my $before = scalar( my @was = log_of($s) );

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is_deeply stderr_lines($r), ["Imported 6 task(s) from $view into refs/karr/*"],
        'the count is all it says';
    my @now = log_of($s);
    is scalar @now, $before, 'the log has no new entry';
    is_deeply import_entries(@now), [], 'and none of an import';

    # The view again, written from what the import left.
    is run( $s, 'materialize', "$view", '--force' )->{exit}, 0, 'the view is written again';
    $r = run( $s, 'import', "$view", qw( --yes --json ) );
    is $r->{exit},   0,  'and imported under --json';
    is $r->{stderr}, '', 'STDERR stays empty';
    is_deeply [ map { $_->{id} } @{ decode_json( $r->{stdout} ) } ], [ 1 .. 6 ],
        'the payload is the array of cards';
    is_deeply import_entries( log_of($s) ), [], 'still no entry of an import';
};

# The view lacks the stamps as the board does: a file another tool wrote for a
# card another tool wrote. Two loads, two times, one card. And the id of karr's
# own card 1 in quotes, which is the same id.
subtest 'a view card without stamps, or with its id in quotes, is not named' => sub {
    my $s    = scene();
    my $view = view_of($s);
    card_file( $view, 2 )->spew_utf8( $RAW{2} );
    card_file( $view, 6 )->spew_utf8( $RAW{6} );
    rewrite_line( card_file( $view, 1 ), 'id', 'id: "1"' );

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is_deeply stderr_lines($r), ["Imported 6 task(s) from $view into refs/karr/*"],
        'the count is all it says';
    is_deeply import_entries( log_of($s) ), [], 'and nothing is logged';
};

# What the stored card does say is compared as before, the stamps it carries
# and the values a load fills in the same way every time included.
subtest 'a card that differs is named and logged, the untouched ones beside it are not' => sub {
    my $s    = scene();
    my $view = view_of($s);

    # Card 2 carries no stamp: another title is another card.
    rewrite_line( card_file( $view, 2 ), 'title', 'title: another title' );
    # Card 3 carries its created: a view without one puts the time of the
    # import where that stamp stood.
    rewrite_line( card_file( $view, 3 ), 'created' );
    # Card 4 carries its updated: the view names another one.
    rewrite_line( card_file( $view, 4 ), 'updated', 'updated: 2026-06-06T06:06:06Z' );
    # Card 5 carries no status and is in backlog for every load.
    rewrite_line( card_file( $view, 5 ), 'status', 'status: done' );

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is_deeply stderr_lines($r),
        [ "Imported 6 task(s) from $view into refs/karr/*", $REPLACED . '2, task 3, task 4, task 5' ],
        'the four cards the view changed are named, cards 1 and 6 are not';
    is_deeply import_entries( log_of($s) ),
        [ [ edit => 2 ], [ edit => 3 ], [ edit => 4 ], [ edit => 5 ] ],
        'and each of the four is logged as an edit';

    my $git = git_at( $s->{clone} );
    is $git->load_task_ref(2)->title,   'another title',        'card 2 has the title of the view';
    is $git->load_task_ref(4)->updated, '2026-06-06T06:06:06Z', 'card 4 its updated';
    is $git->load_task_ref(5)->status,  'done',                 'card 5 its status';
    isnt $git->load_task_ref(3)->created, '2026-01-01T00:00:00Z',
        'and the created of card 3 is gone';
};

done_testing;
