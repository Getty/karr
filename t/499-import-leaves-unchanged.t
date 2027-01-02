#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c short_deadline );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();

use JSON::MaybeXS qw( decode_json );
use Path::Tiny qw( path );
use TestDenied qw( new_scene run refs_dump closed_port_url );
use App::karr::Git;

# Ticket k499, three things about `karr import DIR --yes`:
#
#   1. It wrote every card of the view and the config again, as new commits,
#      also where the board already held what the view says. Nothing changed
#      for a reader, but every import pushed the whole board, and under
#      --local-only the lasting warning then listed every card and the config
#      as not on the remote. A card and a config that are the same are left as
#      they are now -- the same as k509 compares them, so a card of another
#      tool keeps its own bytes and never gets the stamps a materialize made
#      up for it.
#
#   2. When its push failed and the change stayed in the clone, it said
#      nothing about its result. It says what the other writing commands say
#      then: its lines, marked "(saved in this clone, may or may not be on
#      the remote)" after a push that got no answer (k422; "not on the
#      remote" where the remote said no), and the push failure after them.
#
#   3. When it died half way, what it had deleted and replaced by then was
#      neither logged nor named, and the push insurance published it all the
#      same: a deletion reached the remote without a trace.

my $DELETED  = 'Deleted: task ';
my $REPLACED = 'Replaced with different content: task ';
# The remote of that subtest is not reached: nobody measured where it is.
my $SAVED    = ' (saved in this clone, may or may not be on the remote)';

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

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

# The object id every board ref of a repository points at, by ref name.
sub oids {
    my ($repo) = @_;
    return { map { split / /, $_, 2 } split /\n/, refs_dump( $repo, 'refs/karr' ) };
}

sub clone_b {
    my ($s) = @_;
    my $b = "$s->{work}/b";
    system("git clone -q '$s->{origin}' '$b' 2>/dev/null");
    system( 'git', '-C', $b, 'config', 'user.email', 'b@karr.test' );
    system( 'git', '-C', $b, 'config', 'user.name',  'agent-b' );
    is run( { clone => $b }, 'sync' )->{exit}, 0, 'clone B has the board';
    return { clone => $b };
}

# Two cards of karr, two of another tool -- one without stamps, one with its id
# in quotes (k509) -- and a config that says something.
sub mixed_scene {
    my $s   = new_scene( seed => 2 );
    my $git = git_at( $s->{clone} );
    $git->write_ref( 'refs/karr/tasks/3/data', <<'CARD' );
---
id: 3
title: no stamps at all
---

written by plumbing
CARD
    $git->write_ref( 'refs/karr/tasks/4/data', <<'CARD' );
---
title: "id in quotes"
id: "4"
created: 2026-01-01T00:00:00Z
updated: 2026-01-02T03:04:05Z
sprint: 7
---
CARD
    is run( $s, qw( disable --reason ), 'no fleet here' )->{exit}, 0, 'the config says something';
    is run( $s, 'sync' )->{exit}, 0, 'the board is published';
    return $s;
}

subtest 'import of a fresh materialize leaves every ref as it is' => sub {
    my $s      = mixed_scene();
    my $before = oids( $s->{clone} );
    my $origin = oids( $s->{origin} );
    ok exists $before->{'refs/karr/config'}, 'the board has a config ref';
    is scalar( grep { m{/tasks/} } keys %$before ), 4, 'and four cards';

    my $view = view_of($s);
    my $r    = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is_deeply stderr_lines($r), ["Imported 4 task(s) from $view into refs/karr/*"],
        'the count is all it says';
    is_deeply oids( $s->{clone} ),  $before, 'no ref of this clone points at another commit';
    is_deeply oids( $s->{origin} ), $origin, 'and none of the origin';

    # --local-only: nothing was written, so nothing is "not on the remote".
    $r = run( $s, 'import', "$view", qw( --yes --local-only ) );
    is $r->{exit}, 0, 'again under --local-only' or diag $r->{stderr};
    is $r->{stderr}, "Imported 4 task(s) from $view into refs/karr/*\n",
        'no warning about changes that are not on the remote follows';
    is_deeply oids( $s->{clone} ), $before, 'and the refs are as they were';
};

subtest 'a card that differs and a card the view adds are written, the others are not' => sub {
    my $s      = mixed_scene();
    my $view   = view_of($s);
    my $before = oids( $s->{clone} );

    my $one = card_file( $view, 1 );
    ( my $text = $one->slurp_utf8 ) =~ s/^title: seed 1$/title: another title/m or die 'no title';
    $one->spew_utf8($text);
    $view->child( 'tasks', '005-new-in-the-view.md' )->spew_utf8(<<'CARD');
---
id: 5
title: new in the view
status: backlog
priority: medium
class: standard
created: 2026-01-01T00:00:00Z
updated: 2026-01-01T00:00:00Z
---
CARD

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'the import goes through' or diag $r->{stderr};
    is_deeply stderr_lines($r),
        [ "Imported 5 task(s) from $view into refs/karr/*", $REPLACED . '1' ],
        'the replaced card is named';

    my $now = oids( $s->{clone} );
    isnt $now->{'refs/karr/tasks/1/data'}, $before->{'refs/karr/tasks/1/data'},
        'card 1 is another commit';
    ok $now->{'refs/karr/tasks/5/data'}, 'card 5 is there';
    is $now->{$_}, $before->{$_}, "$_ is the commit it was"
        for map( {"refs/karr/tasks/$_/data"} 2, 3, 4 ), 'refs/karr/config';
    is git_at( $s->{clone} )->load_task_ref(1)->title, 'another title', 'card 1 reads as the view says';
    is_deeply [ git_at( $s->{origin} )->list_task_refs ], [ 1 .. 5 ], 'and the origin has all five';
};

# The push fails, the change stays in this clone: the import says what it did,
# as `edit`, `move` and `delete` do (t/333), and ends on the push failure.
subtest 'a push that fails: the import says what it did in this clone' => sub {
    my $s    = new_scene( seed => 3 );
    my $view = view_of($s);
    card_file( $view, 1 )->append_utf8("\nthe view says otherwise\n");
    card_file( $view, 2 )->remove;
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', closed_port_url() ) == 0
        or die 'set-url';

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 1, 'exit 1: the push failed';
    is $r->{stdout}, '', 'nothing on STDOUT';
    like $r->{stderr},
        qr{^\QImported 2 task(s) from $view into refs/karr/*$SAVED\E\n\Q${DELETED}2\E\n\Q${REPLACED}1\E\nPush failed after 3 attempts: the remote 'origin'}m,
        'the count with the note, the deleted and the replaced card, then the push failure'
        or diag $r->{stderr};
    like $r->{stderr}, qr/^Saved in this clone, may or may not be on the remote: /m,
        'which names what is saved in this clone';
    is_deeply import_entries( log_of($s) ), [ [ delete => 2 ], [ edit => 1 ] ],
        'both are in the log of this clone';
    is_deeply [ git_at( $s->{origin} )->list_task_refs ], [ 1, 2, 3 ], 'the origin is as it was';

    # --json: the payload all the same, the two lines on STDERR.
    card_file( $view, 3 )->append_utf8("\nand about card 3 too\n");
    $r = run( $s, 'import', "$view", qw( --yes --json ) );
    is $r->{exit}, 1, '--json: exit 1';
    my $cards = eval { decode_json( $r->{stdout} ) };
    is ref $cards, 'ARRAY', '--json: STDOUT is the array of cards' or diag $r->{stdout};
    is_deeply [ map { $_->{id} } @{ $cards || [] } ], [ 1, 3 ], 'holding cards 1 and 3';
    like $r->{stderr}, qr{^\Q${REPLACED}3\E\nPush failed after 3 attempts}m,
        '--json: the replaced card is named before the push failure';
    unlike $r->{stderr}, qr/^Imported /m, '--json: and there is no count line';

    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', $s->{origin} ) == 0
        or die 'set-url back';
    is run( $s, 'sync' )->{exit}, 0, 'karr sync publishes it';
    is_deeply [ git_at( $s->{origin} )->list_task_refs ], [ 1, 3 ], 'the cards reach the origin';
    is_deeply import_entries( log_of( clone_b($s) ) ),
        [ [ delete => 2 ], [ edit => 1 ], [ edit => 3 ] ], 'and so do the log entries';
};

# An import that changed nothing has nothing of its own to push. With no
# unpublished change in the clone no push is started; with one from an earlier
# command the push is, and fails -- and the count does not call the import
# "saved in this clone": it saved nothing.
subtest 'a push that fails around an import that changed nothing' => sub {
    my $s    = new_scene( seed => 2 );
    my $view = view_of($s);
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', closed_port_url() ) == 0
        or die 'set-url';
    my $before = oids( $s->{clone} );

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit},   0, 'nothing to push: exit 0' or diag $r->{stderr};
    is $r->{stderr}, "Imported 2 task(s) from $view into refs/karr/*\n", 'and the count is all it says';
    is_deeply oids( $s->{clone} ), $before, 'no ref of this clone changed';

    is run( $s, qw( edit 1 -a ), 'kept here', '--local-only' )->{exit}, 0,
        'an earlier command left card 1 unpublished';
    is run( $s, 'materialize', "$view", '--force' )->{exit}, 0, 'the view is written again';
    $before = oids( $s->{clone} );

    $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 1, 'the push of that card fails: exit 1';
    like $r->{stderr},
        qr{^\QImported 2 task(s) from $view into refs/karr/*\E\nPush failed after 3 attempts}m,
        'the count carries no note, and the push failure follows'
        or diag $r->{stderr};
    is_deeply oids( $s->{clone} ), $before, 'and again no ref of this clone changed';
};

# The import stops half way: card 1 is replaced, card 4 deleted, and the ref of
# card 5 cannot be deleted, because a lock nobody releases lies on it (what a
# git process that died leaves behind). The push insurance publishes what was
# done up to there, so that has to be logged and named up to there as well.
subtest 'an import that dies half way names and logs what it did until then' => sub {
    my $s    = new_scene( seed => 5 );
    my $view = view_of($s);
    card_file( $view, 1 )->append_utf8("\nthe view says otherwise\n");
    card_file( $view, $_ )->remove for 4, 5;

    my $lock = path( $s->{clone}, qw( .git refs karr tasks 5 data.lock ) );
    $lock->parent->mkpath;
    $lock->spew_raw('');

    my $r = do {
        local $App::karr::Git::CAS_DEADLINE = short_deadline();
        run( $s, 'import', "$view", '--yes' );
    };
    $lock->remove;
    is $r->{exit}, 1, 'the import fails';
    like $r->{stderr}, qr{gave up updating ref refs/karr/tasks/5/data}, 'on the ref it could not delete';
    unlike $r->{stderr}, qr/^Imported /m, 'it does not say that it imported the view';

    # What reached the origin: the insurance push ran when the command died.
    my $origin = git_at( $s->{origin} );
    is_deeply [ $origin->list_task_refs ], [ 1, 2, 3, 5 ], 'card 4 is gone from the origin';
    like $origin->read_ref('refs/karr/tasks/1/data'), qr/the view says otherwise/,
        'and card 1 there is the one of the view';

    like $r->{stderr},
        qr{^\Q${DELETED}4\E\n\Q${REPLACED}1\E\n(?s:.*)gave up updating ref refs/karr/tasks/5/data},
        'the deleted and the replaced card are named, before the error'
        or diag $r->{stderr};
    is_deeply import_entries( log_of($s) ), [ [ delete => 4 ], [ edit => 1 ] ],
        'both are in the log of this clone';
    is_deeply import_entries( log_of( clone_b($s) ) ), [ [ delete => 4 ], [ edit => 1 ] ],
        'and went out with them: another clone reads what happened to the two cards';
};

# What can be known before the first write is: a view that cannot be imported
# changes no ref.
subtest 'a view with a config that is no board config is refused before any write' => sub {
    my $s    = new_scene( seed => 2 );
    my $view = view_of($s);
    card_file( $view, 1 )->append_utf8("\nthe view says otherwise\n");
    card_file( $view, 2 )->remove;
    my $before = oids( $s->{clone} );

    my $config = $view->child('config.yml');
    ( my $text = $config->slurp_utf8 ) =~ s/^claim_timeout:.*$/claim_timeout: never/m
        or die 'no claim_timeout in the view';
    $config->spew_utf8($text);

    my $r = run( $s, 'import', "$view", '--yes' );
    is $r->{exit}, 1, 'the import is refused' or diag $r->{stderr};
    like $r->{stderr}, qr/claim_timeout/, 'naming the key';
    is_deeply oids( $s->{clone} ), $before, 'and no ref of this clone changed';
};

done_testing;
