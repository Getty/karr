#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Cwd ();
use lib Cwd::abs_path('lib');
use TestGit qw( require_git_c git_at_least );
# First, so that its exit override is in place before any App::karr module
# compiles.
use TestKarr ();
require_git_c();

use Config;
use IO::Socket::INET ();
use POSIX ();
use Path::Tiny qw( path );
use Time::HiRes ();
use TestClosures qw( closures_kill_perl );
use TestDenied qw(
    new_scene run reset_log karr_config origin_has_refs closed_port_url
);
use File::Spec ();
use App::karr::CloneState;
use App::karr::Git;
use App::karr::SyncGuard;

# Ticket k422: a push that ended without an answer from the remote -- stopped
# at KARR_TRANSPORT_TIMEOUT, the connection gone, the remote not reached on
# the last attempt -- was reported as "Saved in this clone, not on the remote"
# and, for the timeout, as a remote that "could not be reached". Neither was
# measured: a slow hook on the remote has been reached, and a push whose reply
# was lost is on the remote. Measured by the hub's reviewer on d2074de: a
# deletion landed, the remote was gone afterwards, and `karr delete` said the
# deletion was "not on the remote".
#
# What is pinned here, per class of App::karr::Git/push_failure:
#
#  - rejected, stale (and denied): the remote answered and did not take the
#    push, so "not on the remote" is measured and stays;
#  - unreachable, other: no answer that says where the change is. Every line
#    says "may or may not be on the remote" -- the saved-here line, the note
#    after the outcome on STDOUT, the lasting warning of later commands, and
#    `karr set-refs`;
#  - a timeout is not an unreachable remote: it names KARR_TRANSPORT_TIMEOUT
#    with the limit that applied and says that the outcome is not known.
#
# Class names, exit codes, retries and what stays in the clone are as they
# were, and are asserted beside the texts.
#
# The timeout has no race in it: the push URL is a socket nobody ever accepts
# on (the silent peer of t/170), so no answer comes however long the wait, and
# the fetch URL is a local path, which the pull reads in this process without
# the git CLI -- the only git commands the timeout can end are the pushes
# (asserted from GIT_TRACE). The lost reply is the remote of t/416 and t/517:
# `git daemon` on a loopback port and a reference-transaction hook that takes
# the daemon down and kills receive-pack once a card is committed. Throwaway
# repositories only.

# Not a substring of "may or may not be on the remote".
my $MEASURED = qr/not on the remote/;
my $AT       = qr/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ/;

my $UNANSWERED_TAIL = qr/ Other clones may not see this yet and may hand out the same card number\./;

# ---------------------------------------------------------------------------
# The lines themselves
# ---------------------------------------------------------------------------

subtest 'which classes are an answer, and the line for each' => sub {
    my $cs = 'App::karr::CloneState';
    can_ok $cs, qw( push_unanswered push_timed_out unanswered_here_line ) or return;
    for my $class (qw( denied rejected stale )) {
        ok !$cs->push_unanswered( { class => $class } ), "$class: the remote answered";
    }
    for my $class (qw( unreachable other )) {
        ok $cs->push_unanswered( { class => $class } ), "$class: no answer";
    }
    ok !$cs->push_unanswered(undef), 'no failure on record: nothing to qualify';

    is $cs->saved_here_line( '#12', 'log', 'next-id' ),
        'Saved in this clone, not on the remote: #12, log, next-id. '
          . 'Other clones do not see this yet and can hand out the same card number.',
        'the measured line is as it was';
    is $cs->unanswered_here_line( '#12', 'log', 'next-id' ),
        'Saved in this clone, may or may not be on the remote: #12, log, next-id. '
          . 'Other clones may not see this yet and may hand out the same card number.',
        'the line after a push without an answer';
    is $cs->unanswered_here_line( '#12 (deleted)', 'log' ),
        'Saved in this clone, may or may not be on the remote: #12 (deleted), log. '
          . 'Other clones may not see this yet.',
        'without the id counter it says nothing about card numbers';
    is $cs->unanswered_here_line('log'),
        'Saved in this clone, may or may not be on the remote: log.',
        'and nothing about other clones for the log alone';
    is $cs->unanswered_here_line(),
        'Saved in this clone, may or may not be on the remote.', 'nor without a name';
    unlike $cs->unanswered_here_line('#1'), $MEASURED,
        'the two lines can be told apart by "not on the remote"';

    ok $cs->push_timed_out( { class => 'unreachable',
        reason => 'the push timed out after 120s, the limit KARR_TRANSPORT_TIMEOUT sets' } ),
        'a push stopped at the limit is a timeout';
    ok $cs->push_timed_out( { class => 'unreachable', reason => 'the push timed out after 120s' } ),
        'so is one recorded by a karr before this wording';
    ok $cs->push_timed_out( { class => 'unreachable', reason => 'the connection timed out' } ),
        'and a connection that timed out';
    ok !$cs->push_timed_out( { class => 'unreachable', reason => 'the connection was refused' } ),
        'a refused connection is none';
    ok !$cs->push_timed_out( { class => 'other', reason => 'request timed out' } ),
        'nor is another class, whatever its reason';
    ok !$cs->push_timed_out(undef), 'nor no failure at all';
};

# ---------------------------------------------------------------------------
# The timeout
# ---------------------------------------------------------------------------

# A socket nobody ever accepts on, for the life of the test: the client
# connects and waits for an answer that never comes.
my $silent = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 50, ReuseAddr => 1,
);

# A published board with one card whose pushes go to the silent peer.
sub silent_scene {
    my (%opt) = @_;
    plan skip_all => "cannot listen on 127.0.0.1: $!" unless $silent;
    plan skip_all => $TestClosures::NO_CLOSURES if $opt{native} && closures_kill_perl();
    $ENV{KARR_NO_CLI_FALLBACK} = $opt{native} ? 1 : '';
    my $s = new_scene( seed => 1 );
    $s->{push_url} = 'git://127.0.0.1:' . $silent->sockport . '/origin.git';
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin',
        $s->{push_url} ) == 0 or die 'git remote set-url --push';
    return $s;
}

# Every git command the log holds, by its name.
sub git_commands {
    my ($s) = @_;
    return () unless $s->{log}->exists;
    return map { /\btrace: built-in: git '?([a-z-]+)/ ? $1 : () } $s->{log}->lines_raw;
}

my %TIMEOUT_REASON = (
    0 => qr/the push timed out after 1s, the limit KARR_TRANSPORT_TIMEOUT sets/,
    1 => qr/the remote did not answer within 1s, the limit KARR_TRANSPORT_TIMEOUT sets/,
);

for my $native ( 0, 1 ) {
    my $route  = $native ? 'native' : 'git CLI';
    my $reason = $TIMEOUT_REASON{$native};

    subtest "$route: a push that timed out says that the outcome is not known" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        local $ENV{KARR_TRANSPORT_TIMEOUT} = 1;
        my $s = silent_scene( native => $native );

        reset_log($s);
        my $r = run( $s, 'create', 'slow card' );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
        # Before this test runs a git of its own.
        my @ran = git_commands($s);

        # What stays as it was.
        is $r->{exit}, 1, 'exit 1';
        like $r->{stderr}, qr/^Push retry 3 of 3\.\.\.$/m, 'three attempts';
        is karr_config($s)->{'karr.lastpushfailure'}, 'unreachable',
            'recorded under the class it always had';
        is_deeply [ grep { /^karr\.readonly/ } keys %{ karr_config($s) } ], [],
            'and no read-only state';
        ok !origin_has_refs( $s->{origin}, 'refs/karr/tasks/2' ),
            'the card is in this clone alone (the silent peer took nothing)';
        unless ($native) {
            is scalar( grep { $_ eq 'push' } @ran ), 3, 'three git push commands';
            is_deeply [ grep { $_ ne 'push' } @ran ], [],
                'and no other git command the timeout could have ended';
        }

        # What is said.
        like $r->{stderr}, qr/^  git push timed out after 1s \(KARR_TRANSPORT_TIMEOUT\) and was killed$/m,
            'every attempt names the setting that ended it' unless $native;
        like $r->{stderr},
            qr/^Push failed after 3 attempts: the remote 'origin' \(\Q$s->{push_url}\E\) gave no answer in time \($reason\)\.$/m,
            'the verdict names the remote, KARR_TRANSPORT_TIMEOUT and the limit that applied';
        like $r->{stderr}, qr/^The outcome is not known: the push may have landed\.$/m,
            'and says that the outcome is not known';
        like $r->{stderr},
            qr/^Saved in this clone, may or may not be on the remote: #2, log, next-id\.$UNANSWERED_TAIL$/m,
            'the saved-here line claims nothing about the remote';
        like $r->{stderr}, qr/^Run 'karr sync' to find out and to publish what is missing\.$/m,
            'and karr sync is what settles it';
        unlike $r->{stderr}, qr/could not be reached|can be reached/,
            'nothing says the remote was not reached';
        unlike $r->{stderr}, $MEASURED, 'and nothing says "not on the remote"';
        like $r->{stdout},
            qr/^Created task 2 \(saved in this clone, may or may not be on the remote\): slow card$/m,
            'stdout names the card with the same reservation';
        unlike $r->{stdout}, $MEASURED, 'and does not say "not on the remote" either';
        like karr_config($s)->{'karr.lastpushreason'}, qr/\A$reason\z/,
            'the recorded reason names the limit too';

        # The lasting warning of a later command.
        $r = run( $s, 'list' );
        is $r->{exit}, 0, 'a later list: exit 0';
        like $r->{stderr},
            qr/^karr: changes that may not be on the remote 'origin': #2, log, next-id\. Last push: $reason \($AT\)\. Run 'karr sync' to find out and to publish what is missing\.$/m,
            'its warning says the same, with the reason and the time';
        unlike $r->{stderr}, qr/still not on the remote|remote unreachable|can be reached/,
            'and neither "still not on the remote" nor "remote unreachable"';

        # A helper ref, pushed once.
        $r = run( $s, 'set-refs', 'refs/karr-k422/hint', 'a hint' );
        is $r->{exit}, 1, 'set-refs: exit 1';
        like $r->{stderr}, qr/^Failed to push refs\/karr-k422\/hint: $reason\.$/m,
            'set-refs names the limit';
        like $r->{stderr},
            qr/^It is saved in this clone, may or may not be on the remote: run the command again once the remote answers\.$/m,
            'and claims nothing about the remote';
        unlike $r->{stderr}, $MEASURED, 'not "not on the remote"';
    };
}

# The push insurance of a command that died after it wrote
# (App::karr::SyncGuard): it has no verdict line of its own, so the setting is
# named by the attempts it lists.
subtest 'git CLI: the push insurance after a timeout claims nothing about the remote' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK};
    local $ENV{KARR_TRANSPORT_TIMEOUT} = 1;
    my $s   = silent_scene();
    my $git = App::karr::Git->new( dir => $s->{clone} );
    $git->write_ref( 'refs/karr/tasks/1/data', "the version of this clone\n" )
        or die 'write the card';

    my ( $said, $flushed ) = ('');
    {
        local $App::karr::Git::WRITES = 1;
        local $SIG{__WARN__} = sub { $said .= join '', @_ };
        my $guard = App::karr::SyncGuard->new( git => $git, quiet => 1 );
        # The lines of the single attempts go to STDERR itself.
        open my $null, '>', File::Spec->devnull or die "open the null device: $!";
        local *STDERR = $null;
        $flushed = App::karr::SyncGuard->flush_armed();
    }
    diag "warned: $said" if $ENV{KARR_TEST_DIAG};
    is $flushed, 1, 'the insurance push ran';

    like $said, qr/\APush failed after 3 attempts\.$/m, 'the push is reported as failed';
    like $said, qr/^Saved in this clone, may or may not be on the remote: #1\. Other clones may not see this yet\.$/m,
        'the saved-here line claims nothing about the remote';
    like $said, qr/^Errors: git push timed out after 1s \(KARR_TRANSPORT_TIMEOUT\) and was killed\b/m,
        'and the attempts it lists name the setting';
    unlike $said, $MEASURED, 'nothing says "not on the remote"';
};

# ---------------------------------------------------------------------------
# The reply that was lost, on a remote that is gone afterwards
# ---------------------------------------------------------------------------

my @DAEMONS;
END {
    local $?;
    for my $pid (@DAEMONS) { kill 'TERM', $pid; waitpid $pid, 0 }
}

# ( port, pid ) of a git daemon serving $work, or nothing.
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

        # Until it listens, however long this host takes, or until it has
        # given up: another process had the port by then.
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

# The hook that takes the write of a card and then the remote away: the
# daemon goes first -- TERM, which `git daemon` hands on to the listener it
# started -- and the reply is lost only once the port is closed, so the order
# is no race.
sub lose_the_reply_and_the_remote {
    my ($s) = @_;
    my $closed = 'for (1..200) { exit 0 unless IO::Socket::INET->new('
      . 'PeerAddr => "127.0.0.1", PeerPort => $ARGV[0] ); '
      . 'select undef, undef, undef, 0.05 }';
    my $hook = path("$s->{origin}/hooks/reference-transaction");
    $hook->spew_raw(<<"HOOK");
#!/bin/sh
[ "\$1" = committed ] || exit 0
grep -q ' refs/karr/tasks/' || exit 0
echo lost >> '$s->{work}/lost'
kill -TERM $s->{daemon}
PERL5OPT= '$^X' -MIO::Socket::INET -e '$closed' $s->{port}
kill -KILL "\$PPID"
HOOK
    chmod 0755, "$hook" or die "chmod $hook: $!";
    return;
}

sub replies_lost {
    my ($s) = @_;
    my $lost = path("$s->{work}/lost");
    return $lost->exists ? scalar $lost->lines : 0;
}

# A published board with two cards in a clone whose remote is the daemon. The
# caller has made KARR_NO_CLI_FALLBACK local.
sub daemon_scene {
    my (%opt) = @_;
    plan skip_all => 'fork is not available on this platform' unless $Config{d_fork};
    plan skip_all => $TestClosures::NO_CLOSURES if $opt{native} && closures_kill_perl();
    plan skip_all => 'the reference-transaction hook needs git 2.28'
        unless git_at_least( 2, 28 );

    $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 2 );
    my ( $port, $pid ) = start_daemon( $s->{work} );
    plan skip_all => 'no git daemon on a loopback port here' unless $port;
    @$s{qw( port daemon )} = ( $port, $pid );
    $s->{url} = "git://127.0.0.1:$port/origin.git";
    system( 'git', '-C', $s->{clone}, 'config', 'remote.origin.url', $s->{url} ) == 0
        or die 'git config remote.origin.url';
    $ENV{KARR_NO_CLI_FALLBACK} = $opt{native} ? 1 : '';
    return $s;
}

for my $native ( 0, 1 ) {
    my $route = $native ? 'native' : 'git CLI';

    subtest "$route: a deletion that landed on a remote that is gone afterwards" => sub {
        local $ENV{KARR_NO_CLI_FALLBACK};
        my $s = daemon_scene( native => $native );
        lose_the_reply_and_the_remote($s);

        my $r = run( $s, 'delete', '1', '--yes' );
        diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

        is replies_lost($s), 1, 'the deletion was committed on the origin once, and the reply to it lost';
        ok !origin_has_refs( $s->{origin}, 'refs/karr/tasks/1' ),
            'the card is gone on the remote: the push landed';
        ok origin_has_refs( $s->{origin}, 'refs/karr/tasks/2' ), 'the other card is there';

        # What stays as it was.
        is $r->{exit}, 1, 'exit 1: nothing told this clone so';
        like $r->{stderr}, qr/^Push retry 3 of 3\.\.\.$/m, 'three attempts';
        like karr_config($s)->{'karr.lastpushfailure'} // '', qr/\A(?:unreachable|other)\z/,
            'recorded as a failure without an answer';

        # What is said.
        like $r->{stderr}, qr/^Push failed after 3 attempts\b/m, 'the push is reported as failed';
        like $r->{stderr},
            qr/^Saved in this clone, may or may not be on the remote: #1 \(deleted\)[^.]*\. Other clones may not see this yet\b/m,
            'the saved-here line says that it may be on the remote';
        unlike $r->{stderr}, $MEASURED, 'nothing says "not on the remote", which it is';
        unlike $r->{stderr}, qr/Other clones do not see this yet/, 'nor that other clones do not see it';
        like $r->{stdout},
            qr/^Deleted task 1 \(saved in this clone, may or may not be on the remote\): seed 1$/m,
            'stdout names the deletion with the same reservation';

        # The lasting warning of a later command is computed from what this
        # clone last saw on the remote, which the lost reply never updated.
        $r = run( $s, 'list' );
        like $r->{stderr},
            qr/^karr: changes that may not be on the remote 'origin': #1 \(deleted\)/m,
            'a later command does not call the deletion "still not on the remote"';
        unlike $r->{stderr}, qr/still not on the remote/, 'in no line';
    };
}

# ---------------------------------------------------------------------------
# The remote that was not reached at any attempt: same class, same lines
# ---------------------------------------------------------------------------

subtest 'a refused connection: the verdict stays, the saved-here line claims nothing' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s   = new_scene( seed => 1 );
    my $url = closed_port_url();
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', $url ) == 0
        or die 'git remote set-url --push';

    my $r = run( $s, 'edit', '1', '-a', 'a note' );
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr},
        qr/^Push failed after 3 attempts: the remote 'origin' \(\Q$url\E\) could not be reached \(.+\)\.$/m,
        'the last attempt did not reach the remote, and the verdict says so';
    unlike $r->{stderr}, qr/KARR_TRANSPORT_TIMEOUT|outcome is not known/, 'it is no timeout';
    like $r->{stderr},
        qr/^Saved in this clone, may or may not be on the remote: #1, log\. Other clones may not see this yet\.$/m,
        'the saved-here line speaks for all three attempts, and knows of none where the change is';
    like $r->{stderr}, qr/^Run 'karr sync' to retry once the remote can be reached\.$/m,
        'the advice is as it was';
    like $r->{stdout},
        qr/^Updated task 1 \(saved in this clone, may or may not be on the remote\): seed 1$/m,
        'and so is the note on stdout';

    $r = run( $s, 'list' );
    like $r->{stderr},
        qr/^karr: changes that may not be on the remote 'origin': #1, log\. Last push: remote unreachable \($AT\)\. Run 'karr sync' once the remote can be reached\.$/m,
        'the lasting warning keeps its reason and says "may not be"';

    $r = run( $s, 'set-refs', 'refs/karr-k422/hint', 'a hint' );
    is $r->{exit}, 1, 'set-refs: exit 1';
    like $r->{stderr},
        qr/^It is saved in this clone, may or may not be on the remote: run the command again once the remote answers\.$/m,
        'set-refs claims nothing about the remote either';
};

# ---------------------------------------------------------------------------
# The remote that answered: "not on the remote" is measured and stays
# ---------------------------------------------------------------------------

subtest 'a push the remote rejected is not on the remote, and every line says so' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s    = new_scene( seed => 1 );
    my $hook = path("$s->{origin}/hooks/pre-receive");
    $hook->spew_raw("#!/bin/sh\necho 'no pushes today' >&2\nexit 1\n");
    chmod 0755, "$hook" or die "chmod $hook: $!";

    my $r = run( $s, 'edit', '1', '-a', 'a note' );
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/^Push rejected by the remote\.$/m, 'the push was rejected';
    is karr_config($s)->{'karr.lastpushfailure'}, 'rejected', 'and recorded as that';
    like $r->{stderr},
        qr/^Saved in this clone, not on the remote: #1, log\. Other clones do not see this yet\.$/m,
        'the saved-here line says "not on the remote": the remote said no';
    like $r->{stdout}, qr/^Updated task 1 \(saved in this clone, not on the remote\): seed 1$/m,
        'and so does the note on stdout';
    unlike $r->{stderr} . $r->{stdout}, qr/may or may not/, 'no reservation where there is none';

    $r = run( $s, 'list' );
    like $r->{stderr},
        qr/^karr: changes still not on the remote 'origin': #1, log\. Last push: rejected by the remote \($AT\)\./m,
        'the lasting warning says "still not on the remote"';
};

# ---------------------------------------------------------------------------
# The lasting warning, from what git config holds about the last push
# ---------------------------------------------------------------------------

subtest 'the lasting warning, by the class of the last failed push' => sub {
    my $s = new_scene( seed => 1 );
    is run( $s, 'edit', '1', '-a', 'kept here', '--local-only' )->{exit}, 0,
        'a change that was never pushed';

    my $warning = sub {
        my ( $class, $reason ) = @_;
        system("git -C '$s->{clone}' config --remove-section karr 2>/dev/null");
        if ( defined $class ) {
            my %kv = ( lastPushFailure => $class, lastPushReason => $reason,
                       lastPushAt => '2027-01-02T10:00:00Z' );
            system( 'git', '-C', $s->{clone}, 'config', "karr.$_", $kv{$_} ) == 0
                or die "git config karr.$_" for sort keys %kv;
        }
        my ($line) = grep { /\Akarr: changes / } split /\n/, run( $s, 'list' )->{stderr};
        return $line // '';
    };
    my $at = '\(2027-01-02T10:00:00Z\)';

    is $warning->(),
        "karr: changes still not on the remote 'origin': #1, log. Run 'karr sync' to publish them.",
        'no failed push on record (--local-only): measured, as it was';
    like $warning->( rejected => 'pre-receive hook declined' ),
        qr/\Akarr: changes still not on the remote 'origin': #1, log\. Last push: rejected by the remote $at\./,
        'rejected: measured, as it was';
    like $warning->( stale => 'the remote had changed' ),
        qr/\Akarr: changes still not on the remote 'origin': #1, log\. Last push: the remote had changed $at\./,
        'stale: measured, as it was';
    is $warning->( unreachable => 'the connection was refused' ),
        "karr: changes that may not be on the remote 'origin': #1, log. "
          . "Last push: remote unreachable (2027-01-02T10:00:00Z). "
          . "Run 'karr sync' once the remote can be reached.",
        'unreachable: "may not be", with the reason as it was';
    is $warning->( other => 'the remote end hung up unexpectedly' ),
        "karr: changes that may not be on the remote 'origin': #1, log. "
          . "Last push: failed: the remote end hung up unexpectedly (2027-01-02T10:00:00Z). "
          . "Run 'karr sync' to retry.",
        'other: "may not be", with the reason as it was';
    is $warning->( unreachable => 'the push timed out after 120s' ),
        "karr: changes that may not be on the remote 'origin': #1, log. "
          . "Last push: the push timed out after 120s (2027-01-02T10:00:00Z). "
          . "Run 'karr sync' to find out and to publish what is missing.",
        'a timeout recorded by a karr before this wording is no unreachable remote either';
};

done_testing;
