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
use Path::Tiny qw( path );
use POSIX ();
use App::karr::BoardStore;
use App::karr::Git;
use App::karr::Encoding qw( from_octets json_decode to_octets );
use App::karr::Task;

# Ticket k502: a card whose lines end in CRLF, or with a byte order mark in
# front of its opening `---`, was no card to the parser. `karr show N` and
# `karr list` stopped with "Task N cannot be read ...: Invalid task format" --
# one such card stopped every walk over the board -- and `karr import` refused
# the whole view for it.
#
# What is a card is decided in one place, App::karr::Task::_parse_content, and
# the claim check for a card that cannot be read (for_claim_check, k465) goes
# through the same place, so the two cannot answer differently. The set:
#
#   in   CRLF line endings, in the frontmatter and in the body -- with any
#        number of CRs in front of the LF, which is what a second text-mode
#        write under Windows makes of a CRLF;
#        one byte order mark in front of the opening `---`;
#        spaces and tabs after the opening or the closing `---`.
#        These are what an editor or a checkout under Windows does to a file
#        without anyone meaning to change it, and none of them can be taken
#        for anything else.
#
#   out  CR-only line endings: no tool in use writes them, and YAML reads a
#        bare CR inside a value as a line break, so taking them for line ends
#        would change values;
#        a blank line or any other text before the opening `---`: a file that
#        does not start with the frontmatter marker is no card by the
#        kanban-md format, and guessing there turns any Markdown into a card.
#        These stay what they were: "Invalid task format", and nothing for the
#        claim check to read. What `karr delete` then does with a claim that
#        stands in such a text is not decided by this file and not pinned here.
#
# A card that is in reads as its LF twin, field for field. Reading it writes
# nothing; what karr writes when the card is changed is LF with no mark, as for
# every card.

my $MARK  = "\x{FEFF}";
my $BYTES = "\xEF\xBB\xBF";    # the mark where a blob came through undecoded

sub stamp { return POSIX::strftime( '%Y-%m-%dT%H:%M:%SZ', gmtime( time - ( $_[0] // 0 ) ) ) }
my $AT = stamp();

my @BODY = (
    'First paragraph.', '', "Second, with an umlaut: \x{e4}.", '---', 'After a rule.',
);

# The card as a document. %o: eol and body_eol are the line endings of the
# frontmatter and of the body, bom and before go in front of the opening
# delimiter (before first), open and close behind the two delimiters. invalid
# puts a single value where the tag list goes: a frontmatter that reads in a
# document that is no task.
sub doc {
    my (%o)  = @_;
    my $eol  = $o{eol}      // "\n";
    my $beol = $o{body_eol} // $eol;
    my @fm   = (
        'id: 6',
        'title: ' . ( $o{title} // "Twin \x{e4}\x{20ac}" ),
        'status: todo',
        'priority: high',
        'class: expedite',
        'assignee: anna',
        ( $o{invalid} ? 'tags: urgent' : 'tags: [windows, editor]' ),
        'due: 2027-03-01',
        'estimate: 2h',
        'depends_on: [1, 2]',
        'claimed_by: someone',
        'claimed_at: ' . $AT,
        'created: 2027-01-01T10:00:00Z',
        'updated: 2027-01-01T11:00:00Z',
        'started: 2027-01-01T10:30:00Z',
        'sprint: 7',
        'notes: |',
        '  first line',
        '  second line',
    );
    return join '', ( $o{before} // '' ), ( $o{bom} // '' ),
        '---' . ( $o{open} // '' ) . $eol,
        map( {"$_$eol"} @fm ),
        '---' . ( $o{close} // '' ) . $eol,
        map {"$_$beol"} '', @BODY;
}

my @IN = (
    [ 'CRLF in frontmatter and body',            { eol => "\r\n" } ],
    [ 'CRLF frontmatter and an LF body',         { eol => "\r\n", body_eol => "\n" } ],
    [ 'LF frontmatter and a CRLF body',          { body_eol => "\r\n" } ],
    [ 'a byte order mark',                       { bom => $MARK } ],
    [ 'a byte order mark and CRLF',              { bom => $MARK, eol => "\r\n" } ],
    [ 'a byte order mark as its three bytes',    { bom => $BYTES } ],
    [ 'a space after the opening ---',           { open => ' ' } ],
    [ 'a tab after the opening ---',             { open => "\t" } ],
    [ 'a space after the closing ---',           { close => ' ' } ],
    [ 'CRLF, spaces and tabs after both ---',    { eol => "\r\n", open => " \t", close => "\t " } ],
    [ 'CR CR LF',                                { eol => "\r\r\n" } ],
    [ 'all of it at once',
      { bom => $MARK, eol => "\r\n", open => ' ', close => ' ' } ],
);

my @OUT = (
    [ 'CR-only line endings',                    { eol => "\r" } ],
    [ 'a blank line before the opening ---',     { before => "\n" } ],
    [ 'a CRLF blank line before the opening ---', { before => "\r\n", eol => "\r\n" } ],
    [ 'text before the opening ---',             { before => "# A heading\n" } ],
    [ 'a space before the opening ---',          { before => ' ' } ],
    [ 'text after the opening ---',              { open => ' card' } ],
    [ 'two byte order marks',                    { bom => $MARK . $MARK } ],
    [ 'a byte order mark after a blank line',    { before => "\n", bom => $MARK } ],
);

# A document as a file holds it, and as the ref reader hands it out: chomped
# of one newline, which leaves a CR at the end of a CRLF document.
sub both_forms {
    my ($doc) = @_;
    ( my $chomped = $doc ) =~ s/\n\z//;
    return ( [ 'as a file holds it', $doc ], [ 'as read from a ref', $chomped ] );
}

sub died_with {
    my ($code) = @_;
    local $@;
    return eval { $code->(); 1 } ? undef : "$@";
}

my $FORMAT = "Invalid task format\n";
my $TWIN   = App::karr::Task->from_string( doc(), ref_id => 6 );

# ---- the parser ---------------------------------------------------------------

subtest 'the LF twin is the card these scenes compare with' => sub {
    is $TWIN->title, "Twin \x{e4}\x{20ac}", 'title';
    is $TWIN->body, join( "\n", @BODY ), 'body';
    is_deeply $TWIN->tags, [qw( windows editor )], 'tags';
    is $TWIN->extra->{notes}, "first line\nsecond line\n", 'a block scalar beside the modelled fields';
    is $TWIN->claimed_by, 'someone', 'claimed';
};

for my $case (@IN) {
    my ( $name, $shape ) = @$case;
    subtest "Task: $name reads as the LF twin" => sub {
        for my $form ( both_forms( doc(%$shape) ) ) {
            my ( $how, $doc ) = @$form;
            isnt $doc, doc(), "$how: the document is not the twin's";
            my $task = eval { App::karr::Task->from_string( $doc, ref_id => 6 ) };
            ok $task, "$how: it is a task" or do { diag $@; next };
            is_deeply $task->to_json_hash, $TWIN->to_json_hash, '... with every field of the twin';
            is $task->body, $TWIN->body, '... and its body, line ends LF';
            is $task->to_markdown, $TWIN->to_markdown,
                '... written as the twin is: LF, no mark, nothing after a ---';
            ok !$task->has_frontmatter_id, '... under the id its frontmatter names';
            is_deeply [ App::karr::Task->stamped_by_load($doc) ], [],
                '... with both stamps read from it';
        }
    };
}

for my $case (@OUT) {
    my ( $name, $shape ) = @$case;
    subtest "Task: $name is no card, to the reader and to the claim check alike" => sub {
        for my $kind ( [ 'a valid card', {} ], [ 'a frontmatter that is no task', { invalid => 1 } ] ) {
            for my $form ( both_forms( doc( %$shape, %{ $kind->[1] } ) ) ) {
                my ( $how, $doc ) = @$form;
                my $what = "$kind->[0], $how";
                like $doc, qr/claimed_by: someone/, "$what: the text names a holder";
                is died_with( sub { App::karr::Task->from_string( $doc, ref_id => 6 ) } ),
                    $FORMAT, '... the reader says it is no task format';
                is died_with( sub { App::karr::Task->stamped_by_load($doc) } ),
                    $FORMAT, '... stamped_by_load says the same';
                is_deeply [ App::karr::Task->for_claim_check( $doc, ref_id => 6 ) ], [],
                    '... and the claim check reads nothing';
            }
        }
    };
}

# The claim check and the reader are asked about the same frontmatter. Where
# the card reads, the check names the claim the card carries; where the
# frontmatter reads and the card does not (k465), the reader's complaint is
# about the card and no longer about the format, and the claim is there.
for my $case (@IN) {
    my ( $name, $shape ) = @$case;
    subtest "Task: $name, the claim check reads what the reader reads" => sub {
        for my $form ( both_forms( doc(%$shape) ) ) {
            my ( $how, $doc ) = @$form;
            my $task  = eval { App::karr::Task->from_string( $doc, ref_id => 6 ) };
            my $claim = App::karr::Task->for_claim_check( $doc, ref_id => 6 );
            ok $task && $claim, "$how: both read the card" or next;
            is $claim->claimed_by, $task->claimed_by, '... the same holder';
            is $claim->claimed_at, $task->claimed_at, '... the same stamp';
            is $claim->status,     $task->status,     '... the same status';
        }
        for my $form ( both_forms( doc( %$shape, invalid => 1 ) ) ) {
            my ( $how, $doc ) = @$form;
            my $why = died_with( sub { App::karr::Task->from_string( $doc, ref_id => 6 ) } );
            like $why, qr/\AFrontmatter field 'tags' must be a list/,
                "$how, tags a single value: the reader got as far as the fields";
            my $claim = App::karr::Task->for_claim_check( $doc, ref_id => 6 );
            ok $claim, '... and the claim check reads the frontmatter' or next;
            is $claim->claimed_by, 'someone', '... the holder, with no CR on it';
            is $claim->claimed_at, $AT,       '... the stamp';
            is $claim->status,     'todo',    '... the status';
        }
    };
}

subtest 'Task: a CR that ends no line is a character of the body' => sub {
    my $doc  = "---\nid: 6\ntitle: Lone\n---\n\none\rtwo\nthree\r\n";
    my $task = eval { App::karr::Task->from_string( $doc, ref_id => 6 ) };
    ok $task, 'the card reads' or do { diag $@; return };
    is $task->body, "one\rtwo\nthree", 'the CR inside a line stays, the one before an LF goes';
};

subtest 'Task: from_file reads such a file, and save writes it back LF' => sub {
    my $dir  = path( tempdir( CLEANUP => 1 ) );
    my $file = $dir->child('006-twin.md');
    $file->spew_raw( to_octets( doc( bom => $MARK, eol => "\r\n", open => ' ' ) ) );

    my $task = eval { App::karr::Task->from_file($file) };
    ok $task, 'a file with a mark, CRLF and a space after --- is a task'
        or do { diag $@; return };
    is $task->to_markdown, $TWIN->to_markdown, '... the twin';
    is $file->slurp_raw, to_octets( doc( bom => $MARK, eol => "\r\n", open => ' ' ) ),
        'reading left the file as it was';

    $task->save;
    is $file->slurp_raw, to_octets( $TWIN->to_markdown ), 'save writes LF and no mark';

    $file->spew_raw( to_octets( doc( eol => "\r" ) ) );
    my $why = died_with( sub { App::karr::Task->from_file($file) } );
    is $why, "Invalid task format ($file)\n", 'a CR-only file is refused, by name';
};

# ---- on a board ---------------------------------------------------------------

sub data_ref { return 'refs/karr/tasks/' . $_[0] . '/data' }

sub git_out {
    my (@args) = @_;
    open my $fh, '-|', 'git', @args or die "git @args: $!";
    my $out = do { local $/; <$fh> };
    close $fh or die "git @args failed";
    chomp $out;
    return $out;
}

# Puts these bytes at a task ref with git itself, past every layer of karr.
sub plant_bytes {
    my ( $repo, $id, $bytes ) = @_;
    my $dir = tempdir( CLEANUP => 1 );
    path("$dir/data")->spew_raw($bytes);

    local $ENV{GIT_INDEX_FILE} = "$dir/index";
    my $blob = git_out( '-C', $repo, 'hash-object', '-w', '--no-filters', "$dir/data" );
    git_out( '-C', $repo, 'update-index', '--add', '--cacheinfo', "100644,$blob,data" );
    my $tree   = git_out( '-C', $repo, 'write-tree' );
    my $commit = git_out( '-C', $repo, 'commit-tree', '-m', 'planted', $tree );
    git_out( '-C', $repo, 'update-ref', data_ref($id), $commit );
    return;
}

# Cards 1 and 2, which card 6 depends on, and card 6 as these bytes.
sub scene {
    my ($bytes) = @_;
    my $repo = tempdir( CLEANUP => 1 );
    for my $args ( [ 'init', '-q', $repo ],
        [ '-C', $repo, 'config', 'user.email', 'test@example.com' ],
        [ '-C', $repo, 'config', 'user.name',  'Test User' ] )
    {
        system( 'git', @$args ) == 0 or die "git @$args";
    }
    my $init = run_karr( $repo, 'init', '--name', 'CRLF Board' );
    is $init->{exit}, 0, 'karr init' or diag $init->{stderr};

    my $git = App::karr::Git->new( dir => $repo );
    $git->save_task_ref( App::karr::Task->new(
        id      => $_,
        title   => ( 'One', 'Two' )[ $_ - 1 ],
        status  => 'todo',
        created => '2027-01-01T09:00:00Z',
        updated => '2027-01-01T09:00:00Z',
    ) ) for 1 .. 2;
    plant_bytes( $repo, 6, $bytes ) if defined $bytes;
    # The counter a board with these cards has: an import then finds nothing to
    # move there either.
    App::karr::BoardStore->new( git => $git )->set_next_id(7);
    return ( $repo, $git );
}

# The card at a ref as it is stored, untouched by any parser.
sub stored {
    my ( $git, $id ) = @_;
    return App::karr::Git->new( dir => $git->dir->stringify )->read_ref( data_ref($id) );
}

# The object id every board ref points at, by ref name.
sub refs {
    my ($repo) = @_;
    return { map { reverse split / /, $_, 2 }
        split /\n/, git_out( '-C', $repo, 'for-each-ref', '--format=%(objectname) %(refname)', 'refs/karr' ) };
}

sub row_6 {
    my ($stdout) = @_;
    my $rows = eval { json_decode( from_octets($stdout) ) } || [];
    my ($row) = grep { $_->{id} == 6 } @$rows;
    return $row;
}

my @READS = ( [qw( show 6 )], [qw( show 6 --json )], [qw( show 6 --compact )],
    [qw( list --compact )], [qw( board )] );

# What the reading commands say about the LF twin, on a board of its own.
my %TWIN_SAYS;
subtest 'the LF twin on a board' => sub {
    my ( $repo, $git ) = scene( to_octets( doc() ) );
    for my $argv ( @READS, [qw( list --json )] ) {
        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 0, "@$argv exits 0" or diag $r->{stderr};
        is $r->{stderr}, '', '... with nothing on STDERR';
        $TWIN_SAYS{"@$argv"} = $r->{stdout};
    }
    like $TWIN_SAYS{'show 6'}, qr/^Task #6: Twin /m, 'show 6 shows the card';
    is row_6( $TWIN_SAYS{'list --json'} )->{title}, "Twin \x{e4}\x{20ac}", 'list --json has its row';
};

my $HELD = "Task 6 is claimed by someone:\n  karr edit 6 --release\n"
    . "  karr delete 6 --yes --claim someone\n1 of 1 ids failed\n";

for my $case (
    [ 'CRLF in frontmatter and body',   { eol => "\r\n" },                 qr/\A---\r\n/ ],
    [ 'LF frontmatter and a CRLF body', { body_eol => "\r\n" },            qr/\n---\n\r\nFirst paragraph\.\r\n/ ],
    [ 'a byte order mark',              { bom => $MARK },                  qr/\A\x{FEFF}---\n/ ],
    [ 'a byte order mark and CRLF',     { bom => $MARK, eol => "\r\n" },   qr/\A\x{FEFF}---\r\n/ ],
    [ 'a space after the opening ---',  { open => ' ' },                   qr/\A--- \n/ ],
    )
{
    my ( $name, $shape, $as_planted ) = @$case;
    subtest "$name: the board reads with the card on it" => sub {
        my $doc = doc(%$shape);
        my ( $repo, $git ) = scene( to_octets($doc) );
        my $before = refs($repo);
        like stored( $git, 6 ), $as_planted, 'the ref holds the card as it was planted';

        for my $argv (@READS) {
            my $r = run_karr( $repo, @$argv );
            is $r->{exit}, 0, "@$argv exits 0" or diag $r->{stderr};
            is $r->{stderr}, '', '... with nothing on STDERR';
            is $r->{stdout}, $TWIN_SAYS{"@$argv"}, '... and says what it says of the LF twin';
        }
        my $list = run_karr( $repo, qw( list --json ) );
        is $list->{exit}, 0, 'list --json exits 0' or diag $list->{stderr};
        is_deeply row_6( $list->{stdout} ), row_6( $TWIN_SAYS{'list --json'} ),
            '... with the row of the LF twin';

        # The claim in it is a claim like any other: the card reads, so the
        # refusal is the one every card gets, release offered.
        my $other = run_karr( $repo, qw( delete 6 --yes --claim other-agent ) );
        is $other->{exit}, 1, 'delete 6 under another name: exit 1' or diag $other->{stderr};
        is $other->{stderr}, $HELD, '... refused as on any claimed card';

        is_deeply refs($repo), $before, 'none of this wrote a ref: reading is no reason to rewrite';

        my $edit = do {
            local $ENV{KARR_CLAIM} = 'someone';
            run_karr( $repo, qw( edit 6 -a ), 'A note.' );
        };
        is $edit->{exit}, 0, 'the holder edits the card' or diag $edit->{stderr};
        my $now = stored( $git, 6 );
        like $now, qr/\A---\n/, 'what is written starts with the bare delimiter';
        unlike $now, qr/\r/,        '... holds no CR';
        unlike $now, qr/\x{FEFF}/,  '... and no mark';
        my $back = eval { App::karr::Task->from_string( $now, ref_id => 6 ) };
        ok $back, '... and reads' or do { diag $@; return };
        is $back->body, $TWIN->body . "\n\nA note.", 'the note follows the body of the twin';
        my ( $got, $want ) = ( $back->to_frontmatter, $TWIN->to_frontmatter );
        delete $_->{updated} for $got, $want;
        is_deeply $got, $want, '... under the frontmatter of the twin';
    };
}

# A blob that is no valid UTF-8 is handed through as its bytes, so there the
# mark is three of them. With and without it, it is the same card.
subtest 'a byte order mark on a blob that is no UTF-8' => sub {
    my $plain = to_octets( doc( title => 'Plain' ) ) . "caf\xE9\n";
    my ( $twin_repo, $twin_git ) = scene($plain);
    my ( $repo,      $git )      = scene( $BYTES . $plain );
    like stored( $git, 6 ), qr/\A\xEF\xBB\xBF---\n/, 'the ref reads as bytes, mark included';

    for my $argv ( [qw( show 6 --json )], [qw( list --compact )] ) {
        my $want = run_karr( $twin_repo, @$argv );
        is $want->{exit}, 0, "@$argv without the mark exits 0" or diag $want->{stderr};
        my $r = run_karr( $repo, @$argv );
        is $r->{exit}, 0, "@$argv with it exits 0" or diag $r->{stderr};
        is $r->{stdout}, $want->{stdout}, '... and says the same';
    }
};

# The frontmatter reads and the card does not: k465's case, in the shapes this
# card takes in. The claim in it holds against another agent's delete, and the
# refusal is the one for a card no command can read.
my $HELD_UNREADABLE =
    "Task 6 is claimed by someone:\n  karr delete 6 --yes --claim someone\n1 of 1 ids failed\n";

for my $case (
    [ 'a space after the opening ---', { open => ' ' } ],
    [ 'a mark, CRLF and a space after the opening ---',
      { bom => $MARK, eol => "\r\n", open => ' ' } ],
    )
{
    my ( $name, $shape ) = @$case;
    subtest "$name, tags a single value: the claim holds" => sub {
        my ( $repo, $git ) = scene( to_octets( doc( %$shape, invalid => 1 ) ) );
        my $before = refs($repo);

        my $show = run_karr( $repo, qw( show 6 ) );
        is $show->{exit}, 1, 'show 6 exits 1' or diag $show->{stderr};
        is $show->{stderr},
            "Task 6 cannot be read (refs/karr/tasks/6/data): "
            . "Frontmatter field 'tags' must be a list, not a single value\n",
            '... for the tags, not for the format';

        for my $claim ( [], [qw( --claim other-agent )] ) {
            my $r = run_karr( $repo, qw( delete 6 --yes ), @$claim );
            is $r->{exit}, 1, "delete 6 --yes @$claim: exit 1" or diag $r->{stderr};
            is $r->{stderr}, $HELD_UNREADABLE, '... refused, naming someone';
        }
        is_deeply refs($repo), $before, 'no ref moved';

        my $own = run_karr( $repo, qw( delete 6 --yes --claim someone ) );
        is $own->{exit}, 0, 'the holder deletes it' or diag $own->{stderr};
        is $own->{stdout}, "Deleted task 6: (unreadable card)\n", '... as a card that cannot be read';
    };
}

# What is out stays a card no command can read, in the words it always had.
for my $case (
    [ 'CR-only line endings',                { eol    => "\r" } ],
    [ 'a blank line before the opening ---', { before => "\n" } ],
    [ 'text before the opening ---',         { before => "# A heading\n" } ],
    )
{
    my ( $name, $shape ) = @$case;
    subtest "$name: the card cannot be read" => sub {
        my ( $repo, $git ) = scene( to_octets( doc(%$shape) ) );
        my $before = refs($repo);

        for my $argv ( [qw( show 6 )], [qw( list --compact )] ) {
            my $r = run_karr( $repo, @$argv );
            is $r->{exit}, 1, "@$argv exits 1" or diag $r->{stderr};
            is $r->{stderr},
                "Task 6 cannot be read (refs/karr/tasks/6/data): Invalid task format\n",
                '... saying the format is invalid';
            is $r->{stdout}, '', '... and nothing on STDOUT';
        }
        is_deeply refs($repo), $before, 'no ref moved';
    };
}

# ---- import -------------------------------------------------------------------
#
# A view file an editor saved with CRLF or a mark is the card it was. Import
# leaves a card that is the same as it is (k499), and the same is decided on
# what the two say, not on the bytes they are written in.

sub view_of {
    my ($repo) = @_;
    my $view = path( tempdir( CLEANUP => 1 ) )->child('view');
    my $r = run_karr( $repo, 'materialize', "$view" );
    is $r->{exit}, 0, 'the view is written' or do { diag $r->{stderr}; return };
    return $view;
}

sub card_file {
    my ( $view, $id ) = @_;
    my ($file) = $view->child('tasks')->children(qr/\A0*\Q$id\E-.*\.md\z/);
    return $file;
}

subtest 'import: a view file that differs only in these is the card the board holds' => sub {
    my ( $repo, $git ) = scene( to_octets( doc() ) );
    my $view = view_of($repo) or return;
    my $file = card_file( $view, 6 );
    is $file->slurp_raw, to_octets( $TWIN->to_markdown ), 'the view holds the card as karr writes it';
    my $before = refs($repo);

    for my $case (@IN) {
        my ( $name, $shape ) = @$case;
        $file->spew_raw( to_octets( doc(%$shape) ) );
        my $r = run_karr( $repo, 'import', "$view", '--yes' );
        is $r->{exit}, 0, "$name: import exits 0" or diag $r->{stderr};
        is $r->{stderr}, "Imported 3 task(s) from $view into refs/karr/*\n",
            '... naming no card as replaced';
        is_deeply refs($repo), $before, '... and no ref moved';
    }
};

for my $case (
    [ 'CRLF in frontmatter and body',             { eol => "\r\n" } ],
    [ 'a mark, CRLF and a space after the opening ---',
      { bom => $MARK, eol => "\r\n", open => ' ' } ],
    )
{
    my ( $name, $shape ) = @$case;
    subtest "import: a card the board holds with $name is not replaced by its own view" => sub {
        my $doc = doc(%$shape);
        my ( $repo, $git ) = scene( to_octets($doc) );
        my $before = refs($repo);
        ( my $held = $doc ) =~ s/\n\z//;

        my $view = view_of($repo) or return;
        is card_file( $view, 6 )->slurp_raw, to_octets( $TWIN->to_markdown ),
            'the view holds it as karr writes it: LF, no mark';

        my $r = run_karr( $repo, 'import', "$view", '--yes' );
        is $r->{exit}, 0, 'import exits 0' or diag $r->{stderr};
        is $r->{stderr}, "Imported 3 task(s) from $view into refs/karr/*\n",
            '... naming no card as replaced';
        is_deeply refs($repo), $before, '... and no ref moved';
        is stored( $git, 6 ), $held, 'the card keeps the bytes it had';
    };
}

subtest 'import: a CRLF file that says something else replaces the card, written LF' => sub {
    my ( $repo, $git ) = scene( to_octets( doc() ) );
    my $view = view_of($repo) or return;
    card_file( $view, 6 )->spew_raw( to_octets( doc( eol => "\r\n", title => 'Renamed' ) ) );

    my $r = run_karr( $repo, 'import', "$view", '--yes' );
    is $r->{exit}, 0, 'import exits 0' or diag $r->{stderr};
    like $r->{stderr}, qr/^Replaced with different content: task 6$/m, 'card 6 is named as replaced';
    my $now = stored( $git, 6 );
    like $now, qr/^title: Renamed$/m, 'the ref holds the new title';
    unlike $now, qr/\r/, '... and no CR';
};

subtest 'import: a CR-only file is refused by name, and nothing is changed' => sub {
    my ( $repo, $git ) = scene( to_octets( doc() ) );
    my $view = view_of($repo) or return;
    my $file = card_file( $view, 6 );
    $file->spew_raw( to_octets( doc( eol => "\r" ) ) );
    my $before = refs($repo);

    my $r = run_karr( $repo, 'import', "$view", '--yes' );
    is $r->{exit}, 1, 'import exits 1' or diag $r->{stderr};
    like $r->{stderr}, qr/^  Invalid task format \(\Q$file\E\)$/m, 'the file is named with the reason';
    like $r->{stderr}, qr/^No refs were changed\./m, '... and the board is said to be untouched';
    is_deeply refs($repo), $before, '... which it is';
};

done_testing;
