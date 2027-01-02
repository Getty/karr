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

use Config;
use File::Temp qw( tempdir );
use IO::Socket::INET ();
use POSIX ();
use Path::Tiny qw( path );
use Time::HiRes ();
use TestClosures qw( closures_kill_perl );
use TestHttpStub qw( http_stub );
use TestDenied qw(
    new_scene run reset_log karr_config pushes deny allow can_deny
);
use App::karr::CloneState;
use App::karr::Git;

# Ticket k529, the other half of k422. k422 took "not on the remote" away from
# every push that ended without an answer, and drew the line by the class of
# the failure: everything but denied, rejected and stale. That made the line
# too weak where it is certain that nothing landed -- the class 'other' also
# holds the push the remote answered ref by ref (a leftover ref lock: every
# ref "[remote rejected]") and the push that was never sent (a pre-push hook
# in this clone said no) -- and left it too strong in one place: after a push
# without an answer, a later denial cleared the note of it and called what the
# first push may have landed "Still only in this clone, not on the remote".
#
# What decides now is a fact kept with the failure, not its class:
#
#  - the remote answered for every ref the push did not land, or nothing was
#    sent: "not on the remote";
#  - the push ended without either: "may or may not be on the remote", and
#    that stays on record, through later failures and a denial, until a push
#    lands.
#
# The fact comes from the per-ref outcome and from what karr knows about the
# course of the push, never from the text of an error. Class names, exit
# codes and the k422 texts are as they were (t/422 pins the timeout and the
# lost reply and is unchanged). Throwaway repositories only.

my $CS = 'App::karr::CloneState';

my $CARD1   = 'refs/karr/tasks/1/data';
my $COUNTER = 'refs/karr/meta/next-id';

# Not a substring of "may or may not be on the remote".
my $MEASURED = qr/(?<!may or may )not on the remote/;
my $CAUTIOUS = qr/may or may not be on the remote|may not be on the remote/;

sub git_at { return App::karr::Git->new( dir => $_[0] ) }

sub hook {
    my ( $file, $body ) = @_;
    path($file)->parent->mkpath;
    path($file)->spew_raw("#!/bin/sh\n$body\n");
    chmod 0755, "$file" or die "chmod $file: $!";
    return;
}

# Whether this git fails an --atomic push as a whole over a leftover ref lock
# (t/417): a ref store that keeps no lock file per ref has no such scene.
sub lock_fails_the_transaction {
    delete local $ENV{GIT_TRACE};
    my $work = tempdir( CLEANUP => 1 );
    my ( $o, $c ) = ( "$work/o.git", "$work/c" );
    system( 'git', 'init', '-q', '--bare', $o ) == 0 or die 'git init --bare';
    system( 'git', 'init', '-q', $c ) == 0 or die 'git init';
    my $tree = `git -C '$c' hash-object -w -t tree /dev/null`;
    chomp $tree;
    my ( $old, $new ) = map {
        my $oid = `git -C '$c' -c user.name=p -c user.email=p\@karr.test commit-tree $tree -m $_`;
        chomp $oid;
        $oid;
    } qw( old new );
    system("git -C '$c' push -q '$o' $old:$COUNTER $old:refs/karr/config 2>/dev/null") == 0
        or die 'probe: the seeding push failed';
    path("$o/$COUNTER.lock")->spew_raw('');
    my $out = `LC_ALL=C git -C '$c' push --porcelain --atomic '$o' +$new:$COUNTER +$new:refs/karr/config 2>/dev/null`;
    return 2 == ( () = $out =~ /^!.*\(atomic transaction failed\)$/mg ) ? 1 : 0;
}

# ---------------------------------------------------------------------------
# The fact, and the record of it
# ---------------------------------------------------------------------------

subtest 'the fact decides, the class only where there is none' => sub {
    ok !$CS->push_unanswered( { class => 'other', answered => 1 } ),
        'other, answered: the remote said no, or nothing was sent';
    ok $CS->push_unanswered( { class => 'other', answered => 0 } ), 'other, not answered';
    ok $CS->push_unanswered( { class => 'denied', answered => 0 } ),
        'a denial after an attempt without an answer leaves that one open';
    ok $CS->push_unanswered( { class => 'rejected', answered => 0 } ),
        'the fact wins over the class';
    ok !$CS->push_unanswered( { class => 'unreachable', answered => 1 } ), 'in both directions';

    # A failure without the fact: a note of an older karr, a test double.
    ok !$CS->push_unanswered( { class => $_ } ), "$_ without the fact: answered, as before"
        for qw( denied rejected stale );
    ok $CS->push_unanswered( { class => $_ } ), "$_ without the fact: no answer, as before"
        for qw( unreachable other );
};

subtest 'the record in git config, and what lifts it' => sub {
    can_ok $CS, qw( unanswered_recorded push_in_doubt ) or return;
    my $s     = new_scene( seed => 1 );
    my $git   = git_at( $s->{clone} );
    my $state = $CS->for_git($git);
    # Something this clone has not seen on the remote, for the lasting
    # warning.
    system( 'git', '-C', $s->{clone}, 'update-ref', 'refs/karr/meta/k529-probe',
        'refs/karr/config' ) == 0 or die 'git update-ref';
    my $headline = sub { ( grep { /\Akarr: changes / } $state->warning_lines )[0] // '' };

    ok !$state->unanswered_recorded, 'nothing on record in a fresh clone';

    $state->note_push_failure( { class => 'other', reason => 'a lock', answered => 1 } );
    is karr_config($s)->{'karr.lastpushanswered'}, 'yes', 'an answered failure is recorded as answered';
    is $state->last_push_failure->{answered}, 1, 'and read back with the fact';
    ok !$state->unanswered_recorded, 'nothing is in doubt';
    like $headline->(), qr/\Akarr: changes still not on the remote 'origin': /,
        'the lasting warning says "still not on the remote", whatever the class';

    $state->note_push_failure( { class => 'other', reason => 'gone', answered => 0 } );
    is karr_config($s)->{'karr.lastpushanswered'}, 'no', 'a push without an answer is recorded as such';
    is $state->last_push_failure->{answered}, 0, 'and read back';
    ok $state->unanswered_recorded, 'a push without an answer is on record';
    like $headline->(), qr/\Akarr: changes that may not be on the remote 'origin': /,
        'the lasting warning says "may not be"';

    $state->note_push_failure( { class => 'rejected', reason => 'a hook', answered => 1 } );
    my $c = karr_config($s);
    is $c->{'karr.lastpushfailure'}, 'rejected', 'a later failure is the last one';
    is $c->{'karr.lastpushanswered'}, 'no', 'but does not settle the push before it';
    like $headline->(), qr/may not be on the remote/, 'the lasting warning stays cautious';

    $state->learn_denied( { class => 'denied', reason => 'no key', answered => 1 } );
    $c = karr_config($s);
    ok !exists $c->{'karr.lastpushfailure'}, 'a denial clears the last failure: it is the last push now';
    is $c->{'karr.lastpushanswered'}, 'no', 'and keeps the note that a push before it got no answer';
    ok $state->unanswered_recorded, 'which is still on record';
    like $headline->(), qr/may not be on the remote/, 'and the lasting warning of the denied clone says so';

    $state->note_push_landed( sent => 1 );
    $c = karr_config($s);
    ok !( grep { /\Akarr\.lastpush/ } keys %$c ), 'a push that lands lifts all of it'
        or diag explain $c;
    ok !$state->unanswered_recorded, 'nothing on record afterwards';

    $state->note_push_failure( { class => 'other', reason => 'a lock', answered => 1 } );
    $state->learn_denied( { class => 'denied', reason => 'no key', answered => 1 } );
    ok !( grep { /\Akarr\.lastpush/ } keys %{ karr_config($s) } ),
        'a denial after an answered failure keeps nothing';
    $state->clear_read_only;

    # A clone an older karr left its note in: the class and no fact.
    for my $case ( [ other => 1 ], [ unreachable => 1 ], [ rejected => 0 ], [ stale => 0 ] ) {
        my ( $class, $doubt ) = @$case;
        system( 'git', '-C', $s->{clone}, 'config', 'karr.lastPushFailure', $class ) == 0
            or die 'git config';
        $state = $CS->for_git( git_at( $s->{clone} ) );
        is $state->unanswered_recorded ? 1 : 0, $doubt,
            "an old note of class $class, without the fact, is read by its class";
        ok !defined $state->last_push_failure->{answered}, '  and carries no fact';
    }

    # A denial in a clone that cannot say whether the push before it landed.
    my $soft = $CS->denial_message( failure => { class => 'denied', reason => 'no key' },
        unpublished => [ '#2', 'log' ], unknown => 1 );
    like $soft, qr/^Still in this clone, may or may not be on the remote: #2, log\.$/m,
        'the denial names what is still here without calling it "not on the remote"';
    unlike $soft, $MEASURED, 'in no line';
    my $sharp = $CS->denial_message( failure => { class => 'denied', reason => 'no key' },
        unpublished => [ '#2', 'log' ] );
    like $sharp, qr/^Still only in this clone, not on the remote: #2, log\.$/m,
        'without a push in doubt the line is as it was';

    # What the take-back left is this command's own change, which only this
    # command's pushes can have carried: the denied failure says whether one
    # of them ended without an answer.
    $soft = $CS->denial_message(
        failure => { class => 'denied', reason => 'no key', answered => 0 },
        left => ['#3'], unpublished => ['#2'], unknown => 1 );
    like $soft, qr/could not be taken back and is still in this clone, may or may not be on the remote: #3\./,
        'after an attempt without an answer, so does the line about what the take-back left';
    like $soft, qr/^Also still in this clone, may or may not be on the remote: #2\.$/m,
        'and the line after it';
    unlike $soft, $MEASURED, 'in no line';
    my $mixed = $CS->denial_message(
        failure => { class => 'denied', reason => 'no key', answered => 1 },
        left => ['#3'], unpublished => ['#2'], unknown => 1 );
    like $mixed, qr/could not be taken back and is still in this clone, not on the remote: #3\./,
        'a command whose own pushes were all answered left its change "not on the remote"';
    like $mixed, qr/^Also still in this clone, may or may not be on the remote: #2\.$/m,
        'while the older changes are in doubt';
};

subtest 'one command, several attempts: what stays in doubt' => sub {
    my $s   = new_scene( seed => 1 );
    my $git = git_at( $s->{clone} );
    # The end of one failed push, as every public push ends: the class and
    # the finding of its last step, then the settling.
    my $end = sub {
        my ( $remote, $class, @finding ) = @_;
        $git->{_push_failure} = undef;
        $git->_note_push_failure( $remote, $class, 'why', @finding );
        $git->_settle_push( $remote, 0 );
        return $git->push_failure->{answered};
    };

    is $end->( origin => other => 'unsent' ),  1, 'nothing was sent: answered';
    is $end->( origin => other => 'refused' ), 1, 'the remote refused every ref: answered';
    is $end->( origin => $_ ), 1, "$_: an answer in itself" for qw( rejected stale denied );

    is $end->( origin => 'other' ), 0, 'neither: not answered';
    # The remote may still be working on that push, and the refusal after it
    # is then its own lock: nothing but a push that lands settles it.
    is $end->( origin => other => 'unsent' ), 0,
        'nothing sent after an attempt without an answer: that attempt is still open';
    is $end->( origin => other => 'refused' ), 0, 'so it is after a refusal of every ref';
    is $end->( origin => $_ ), 0, "and after $_" for qw( rejected stale denied );
    is $end->( mirror => 'rejected' ), 1, 'another remote has nothing open';

    $git->_settle_push( 'origin', 1 );
    is $end->( origin => 'denied' ), 1, 'a push that landed settles it';
    is $end->( origin => 'unreachable' ), 0, 'a remote that was not reached: not answered';
    is $end->( origin => 'rejected' ), 0, 'and open again';
};

subtest 'what the porcelain of a failed push says about the refs it did not land' => sub {
    my $refused = App::karr::Git->can('_push_rest_was_refused')
        or return fail 'App::karr::Git::_push_rest_was_refused';
    my $line = sub { join "\t", @_ };
    my $out  = join "\n", 'To /srv/o.git',
        $line->( '!', 'aaa:refs/karr/tasks/1/data', '[remote rejected] (atomic transaction failed)' ),
        $line->( '!', 'bbb:refs/karr/log/x',        '[rejected] (atomic push failed)' ),
        $line->( '=', 'ccc:refs/karr/config',       '[up to date]' ),
        'Done', '';
    ok $refused->( $out, [ 'refs/karr/tasks/1/data', 'refs/karr/log/x' ], [] ),
        'every ref refused, by the remote or before it was sent';
    ok $refused->( $out, [ 'refs/karr/tasks/1/data', 'refs/karr/log/x', 'refs/karr/config' ],
        ['refs/karr/config'] ), 'a ref that landed needs no answer';
    ok !$refused->( $out, [ 'refs/karr/tasks/1/data', 'refs/karr/tasks/2/data' ], [] ),
        'a ref without a line was not answered';
    ok !$refused->( '', ['refs/karr/tasks/1/data'], [] ), 'no porcelain at all: not answered';
    my $lost = join "\n", 'To /srv/o.git',
        $line->( '!', 'aaa:refs/karr/tasks/1/data', '[remote failure] (remote failed to report status)' ),
        '';
    ok !$refused->( $lost, ['refs/karr/tasks/1/data'], [] ),
        'a ref the remote gave no status for was not answered, whatever its flag';

    # A remote with two push URLs answers with one block per URL (k526).
    my $no   = $line->( '!', 'aaa:refs/karr/tasks/1/data', '[remote rejected] (hook declined)' );
    my $yes  = $line->( ' ', 'aaa:refs/karr/tasks/1/data', '111..222' );
    my $both = join "\n", 'To /srv/a.git', $no, 'To /srv/b.git', $no, '';
    my $one  = join "\n", 'To /srv/a.git', $no, 'To /srv/b.git', $yes, '';
    ok $refused->( $both, ['refs/karr/tasks/1/data'], [], 2 ), 'two push URLs, refused by both';
    ok !$refused->( $one, ['refs/karr/tasks/1/data'], [], 2 ),
        'refused by one and taken by the other: it is on one of them';
    ok !$refused->( join( "\n", 'To /srv/a.git', $no, '' ), ['refs/karr/tasks/1/data'], [], 2 ),
        'a URL that gave no line did not answer';
    ok !$refused->( $both, ['refs/karr/tasks/1/data'], [], 0 ),
        'nor is anything refused when the number of URLs is not known';

    my $own = App::karr::Git->can('_is_git_transport_url')
        or return fail 'App::karr::Git::_is_git_transport_url';
    ok $own->($_), "git's own transport: $_"
        for '/srv/o.git', '../o.git', 'file:///srv/o.git', 'git://host/o.git',
            'ssh://git@host/o.git', 'git@host:o/r.git', 'git+ssh://host/o.git';
    ok !$own->($_), "a helper's transport: $_"
        for 'https://host/o/r.git', 'http://127.0.0.1:1/x.git', 'ftp://host/o.git',
            'ext::ssh host o.git', 'hg::https://host/repo';
};

# ---------------------------------------------------------------------------
# (a) The remote answered for every ref: a leftover ref lock
# ---------------------------------------------------------------------------

subtest 'a leftover ref lock on the remote: not on the remote' => sub {
    plan skip_all => 'this git does not fail an --atomic push over a leftover ref lock'
        unless lock_fails_the_transaction();
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s    = new_scene( seed => 1 );
    my $lock = path("$s->{origin}/$CARD1.lock");
    $lock->spew_raw('');

    my $r = run( $s, 'edit', '1', '-a', 'a note' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    # What stays as it was.
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/cannot lock ref '\Q$CARD1\E'/, "the remote's own line is shown";
    like $r->{stderr}, qr/^Push failed after 3 attempts\.$/m, 'three attempts, and the verdict as it was';
    my $c = karr_config($s);
    is $c->{'karr.lastpushfailure'}, 'other', "the class stays 'other'";
    ok !exists $c->{'karr.readonly'}, 'the clone stays writable';

    # What is said.
    is $c->{'karr.lastpushanswered'}, 'yes', 'recorded: the remote answered';
    like $r->{stderr},
        qr/^Saved in this clone, not on the remote: #1, log\. Other clones do not see this yet\.$/m,
        'the saved-here line says "not on the remote": the remote refused every ref';
    unlike $r->{stderr}, $CAUTIOUS, 'nothing says "may or may not"';
    like $r->{stdout}, qr/^Updated task 1 \(saved in this clone, not on the remote\): seed 1$/m,
        'stdout marks the outcome the same way';

    $r = run( $s, 'list' );
    like $r->{stderr},
        qr/^karr: changes still not on the remote 'origin': #1, log\. Last push: failed: .*cannot lock ref/m,
        'the lasting warning of a later command says "still not on the remote"';
    unlike $r->{stderr}, $CAUTIOUS, 'in no line';

    $lock->remove;
    $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'with the lock gone, karr sync publishes it' or diag $r->{stderr};
    ok !( grep { /\Akarr\.lastpush/ } keys %{ karr_config($s) } ), 'and the record is lifted';
};

# ---------------------------------------------------------------------------
# (b) Nothing was sent: a pre-push hook in this clone refuses
# ---------------------------------------------------------------------------

my @DAEMONS;
END {
    local $?;
    for my $pid (@DAEMONS) { kill 'TERM', $pid; waitpid $pid, 0 }
}

# ( port, pid ) of a git daemon serving $work, or nothing (t/422).
sub start_daemon {
    my ($work) = @_;
    for ( 1 .. 5 ) {
        my $probe = IO::Socket::INET->new( LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1 )
            or return;
        my $port = $probe->sockport;
        close $probe;

        my $pid = fork;
        return unless defined $pid;
        unless ($pid) {
            open STDOUT, '>',  "$work/daemon.log";
            open STDERR, '>>', "$work/daemon.log";
            { exec( 'git', 'daemon', '--export-all', '--enable=receive-pack', '--reuseaddr',
                '--listen=127.0.0.1', "--port=$port", "--base-path=$work", $work ) }
            POSIX::_exit(1);
        }
        my $deadline = time + 120;
        while ( time < $deadline && waitpid( $pid, POSIX::WNOHANG() ) == 0 ) {
            if ( IO::Socket::INET->new( PeerAddr => '127.0.0.1', PeerPort => $port ) ) {
                push @DAEMONS, $pid;
                return ( $port, $pid );
            }
            Time::HiRes::sleep(0.1);
        }
        kill 'TERM', $pid;
        waitpid $pid, 0;
    }
    return;
}

for my $remote ( 'a local path', 'git://' ) {
    subtest "a pre-push hook in this clone refuses ($remote): not on the remote" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK} = '';
        my $s = new_scene( seed => 1 );
        if ( $remote eq 'git://' ) {
            plan skip_all => 'fork is not available on this platform' unless $Config{d_fork};
            my ( $port, $pid ) = start_daemon( $s->{work} );
            plan skip_all => 'no git daemon on a loopback port here' unless $port;
            system( 'git', '-C', $s->{clone}, 'config', 'remote.origin.url',
                "git://127.0.0.1:$port/origin.git" ) == 0 or die 'git config remote.origin.url';
        }
        my $before = `git -C '$s->{origin}' rev-parse $CARD1`;
        hook( "$s->{clone}/.git/hooks/pre-push", "echo 'pre-push says no' >&2\nexit 1" );

        reset_log($s);
        my $r = run( $s, 'edit', '1', '-a', 'a note' );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        # What stays as it was.
        is $r->{exit}, 1, 'exit 1';
        is pushes($s), 3, 'three attempts';
        like $r->{stderr}, qr/pre-push says no/, "the hook's own line is shown";
        like $r->{stderr}, qr/^Push failed after 3 attempts\.$/m, 'the verdict as it was';
        my $c = karr_config($s);
        is $c->{'karr.lastpushfailure'}, 'other', "the class stays 'other'";
        is `git -C '$s->{origin}' rev-parse $CARD1`, $before, 'the origin is as it was';

        # What is said.
        is $c->{'karr.lastpushanswered'}, 'yes', 'recorded: nothing is in doubt';
        like $r->{stderr},
            qr/^Saved in this clone, not on the remote: #1, log\. Other clones do not see this yet\.$/m,
            'the saved-here line says "not on the remote": nothing was sent';
        unlike $r->{stderr}, $CAUTIOUS, 'nothing says "may or may not"';
        like $r->{stdout}, qr/^Updated task 1 \(saved in this clone, not on the remote\): seed 1$/m,
            'stdout marks the outcome the same way';

        $r = run( $s, 'list' );
        like $r->{stderr},
            qr/^karr: changes still not on the remote 'origin': #1, log\. Last push: failed: pre-push says no /m,
            'the lasting warning of a later command says "still not on the remote"';
        unlike $r->{stderr}, $CAUTIOUS, 'in no line';
    };
}

subtest 'set-refs through the git CLI, refused by the pre-push hook: not on the remote' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 1 );
    # A push URL that is another local path than the fetch URL goes through
    # the git CLI (the native local transport would write to the fetch URL).
    my $other = "$s->{work}/pushed.git";
    system( 'git', 'clone', '-q', '--bare', $s->{origin}, $other ) == 0 or die 'git clone --bare';
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', $other ) == 0
        or die 'git remote set-url --push';
    hook( "$s->{clone}/.git/hooks/pre-push", "echo 'pre-push says no' >&2\nexit 1" );

    my $r = run( $s, 'set-refs', 'refs/probe/k529', 'hello' );
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/^Failed to push refs\/probe\/k529: pre-push says no\.$/m, 'the failure and its reason';
    like $r->{stderr},
        qr/^It is saved in this clone, not on the remote: run the command again once the remote takes it\.$/m,
        'the ref is not on the remote: nothing was sent';
    unlike $r->{stderr}, $CAUTIOUS, 'nothing says "may or may not"';
    is `git -C '$other' for-each-ref refs/probe`, '', 'and it is not there';
};

subtest 'an attempt that ended without an answer, then refused by the hook: still in doubt' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 1 );
    # The first push is killed while its hook runs, which nothing tells this
    # clone apart from a push killed after it sent its refs. The two after it
    # are refused by the hook.
    my $once = "$s->{work}/once";
    hook( "$s->{clone}/.git/hooks/pre-push",
        "if [ ! -e '$once' ]; then : > '$once'; kill -KILL \"\$PPID\"; sleep 5; fi\n"
      . "echo 'pre-push says no' >&2\nexit 1" );

    reset_log($s);
    my $r = run( $s, 'edit', '1', '-a', 'a note' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is $r->{exit}, 1, 'exit 1';
    is pushes($s), 3, 'three attempts';
    like $r->{stderr}, qr/killed by signal 9/, 'the first was killed';
    like $r->{stderr}, qr/pre-push says no/, 'the others were refused by the hook';
    like $r->{stderr}, qr/^Saved in this clone, may or may not be on the remote: #1, log\./m,
        'the saved-here line stays cautious: the first attempt is not accounted for';
    unlike $r->{stderr}, $MEASURED, 'nothing says "not on the remote"';
    like $r->{stdout}, qr/^Updated task 1 \(saved in this clone, may or may not be on the remote\): seed 1$/m,
        'nor does stdout';
    is karr_config($s)->{'karr.lastpushanswered'}, 'no', 'and it is recorded as a push without an answer';
};

# ---------------------------------------------------------------------------
# The native route: an error before anything was sent
# ---------------------------------------------------------------------------

subtest 'native route, a remote answering 403 to the first request: not on the remote' => sub {
    plan skip_all => $TestClosures::NO_CLOSURES if closures_kill_perl();
    my $port = http_stub( 403, 'Forbidden' );
    plan skip_all => 'could not start a local HTTP stand-in' unless $port;
    local $ENV{KARR_NO_CLI_FALLBACK} = 1;
    my $s = new_scene( seed => 1 );
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin',
        "http://127.0.0.1:$port/o/r.git" ) == 0 or die 'git remote set-url --push';

    my $r = run( $s, 'edit', '1', '-a', 'a note' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is $r->{exit}, 1, 'exit 1';
    my $c = karr_config($s);
    is $c->{'karr.lastpushfailure'}, 'other', "the class stays 'other'";
    ok !exists $c->{'karr.readonly'}, 'and the clone writable';
    is $c->{'karr.lastpushanswered'}, 'yes', 'recorded: nothing is in doubt';
    like $r->{stderr}, qr/^Saved in this clone, not on the remote: #1, log\./m,
        'the push ended before libgit2 had sent a ref: not on the remote';
    unlike $r->{stderr}, $CAUTIOUS, 'nothing says "may or may not"';
};

# ---------------------------------------------------------------------------
# A push without an answer, and then a denial
# ---------------------------------------------------------------------------

# A socket nobody ever accepts on (t/170, t/422).
my $silent = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 50, ReuseAddr => 1,
);

subtest 'a push without an answer, then a denied one: the denial does not call the first "not on the remote"' => sub {
    plan skip_all => "cannot listen on 127.0.0.1: $!" unless $silent;
    plan skip_all => 'running as root or on MSWin32: the bare repository cannot be made read-only'
        unless can_deny();
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 1 );

    # The first command: its pushes go to the silent peer and end at the
    # limit.
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin',
        'git://127.0.0.1:' . $silent->sockport . '/origin.git' ) == 0
        or die 'git remote set-url --push';
    my $r = do {
        local $ENV{KARR_TRANSPORT_TIMEOUT} = 1;
        run( $s, 'create', 'probe' );
    };
    is $r->{exit}, 1, 'the first command fails';
    like $r->{stderr}, qr/^Saved in this clone, may or may not be on the remote: #2, log, next-id\./m,
        'without an answer: what it wrote may or may not be on the remote';
    is karr_config($s)->{'karr.lastpushanswered'}, 'no', 'recorded as a push without an answer';

    # The second: the remote can be read and not written.
    system( 'git', '-C', $s->{clone}, 'config', '--unset', 'remote.origin.pushurl' ) == 0
        or die 'git config --unset remote.origin.pushurl';
    deny($s);
    $r = run( $s, 'edit', '1', '-a', 'a note' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    # What stays as it was.
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/^karr: write access to the remote 'origin' \(.*\) was denied: /m, 'the denial';
    like $r->{stderr}, qr/^Nothing was changed: this command's change was taken back/m,
        'the command took its own change back';
    my $c = karr_config($s);
    is $c->{'karr.readonly'}, 'denied', 'the clone is read-only';
    ok !exists $c->{'karr.lastpushfailure'}, 'the last failure is the denial now';

    # What is said about the first command's card.
    like $r->{stderr}, qr/^Still in this clone, may or may not be on the remote: #2, log, next-id\.$/m,
        'the denial names what the first command left, as it may or may not be on the remote';
    unlike $r->{stderr}, qr/not on the remote: [^\n]*#2/, 'and does not call it "not on the remote"';
    is $c->{'karr.lastpushanswered'}, 'no', 'the note of the push without an answer outlives the denial';

    $r = run( $s, 'list' );
    like $r->{stderr}, qr/^karr: this clone cannot write the board: /m, 'the lasting warning of the denied clone';
    like $r->{stderr},
        qr/^karr: changes that may not be on the remote 'origin': #2, log, next-id\. Last push: write access denied /m,
        'names the changes as ones that may not be on the remote';
    unlike $r->{stderr}, qr/still not on the remote/, 'in no line';

    allow($s);
    $r = run( $s, 'sync' );
    is $r->{exit}, 0, 'once the clone can write, karr sync publishes it' or diag $r->{stderr};
    $c = karr_config($s);
    ok !( grep { /\Akarr\.(?:lastpush|readonly)/ } keys %$c ), 'and lifts the whole record'
        or diag explain $c;
    $r = run( $s, 'list' );
    unlike $r->{stderr}, qr/^karr: /m, 'no lasting warning is left';
};

done_testing;
