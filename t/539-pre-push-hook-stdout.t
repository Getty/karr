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
use TestDenied qw( new_scene run reset_log karr_config pushes );
use App::karr::Git;

# Ticket k539, a follow-up to k529. A pre-push hook of this clone that
# refuses the push sent nothing, and k529 says "not on the remote" of it --
# as long as the hook wrote nothing to stdout. git hands the hook's stdout
# through to its own, and karr took any output there for "perhaps sent":
#
#   #!/bin/sh
#   echo "running the checks"
#   echo "the checks failed" >&2
#   exit 1
#
# left "may or may not be on the remote" behind. The safe direction, and the
# wrong line for the hook that prints what it is doing.
#
# What says that git got as far as talking to a remote is a line of its
# porcelain: "To <url>", which opens the lines about one push URL, or a flag
# and a tab, which is a line about a ref. Everything else on stdout is the
# hook's. A hook can print a line of that shape; it is read as git's then,
# and the wording stays cautious. Throwaway repositories only.

# Not a substring of "may or may not be on the remote".
my $MEASURED = qr/(?<!may or may )not on the remote/;
my $CAUTIOUS = qr/may or may not be on the remote|may not be on the remote/;

sub hook {
    my ( $file, $body ) = @_;
    path($file)->parent->mkpath;
    path($file)->spew_raw("#!/bin/sh\n$body\n");
    chmod 0755, "$file" or die "chmod $file: $!";
    return;
}

my $CHATTY = "echo 'running the checks'\necho 'pre-push says no' >&2\nexit 1";

subtest 'a pre-push hook that prints to stdout and refuses: not on the remote' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s      = new_scene( seed => 1 );
    my $before = `git -C '$s->{origin}' rev-parse refs/karr/tasks/1/data`;
    hook( "$s->{clone}/.git/hooks/pre-push", $CHATTY );

    reset_log($s);
    my $r = run( $s, 'edit', '1', '-a', 'a note' );
    diag "stdout: $r->{stdout}\nstderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};

    is $r->{exit}, 1, 'exit 1';
    is pushes($s), 3, 'three attempts';
    like $r->{stderr}, qr/pre-push says no/, "the hook's own line is shown";
    is `git -C '$s->{origin}' rev-parse refs/karr/tasks/1/data`, $before, 'the origin is as it was';

    my $c = karr_config($s);
    is $c->{'karr.lastpushfailure'}, 'other', "the class stays 'other'";
    is $c->{'karr.lastpushanswered'}, 'yes', 'recorded: nothing is in doubt';
    like $r->{stderr},
        qr/^Saved in this clone, not on the remote: #1, log\. Other clones do not see this yet\.$/m,
        'the saved-here line says "not on the remote": nothing was sent';
    unlike $r->{stderr}, $CAUTIOUS, 'nothing says "may or may not"';
    like $r->{stdout}, qr/^Updated task 1 \(saved in this clone, not on the remote\): seed 1$/m,
        'stdout marks the outcome the same way';
    unlike $r->{stdout}, qr/running the checks/, "and does not carry the hook's line";

    $r = run( $s, 'list' );
    like $r->{stderr}, qr/^karr: changes still not on the remote 'origin': #1, log\./m,
        'the lasting warning of a later command says "still not on the remote"';
    unlike $r->{stderr}, $CAUTIOUS, 'in no line';
};

subtest 'set-refs through the git CLI, refused by such a hook: not on the remote' => sub {
    local $ENV{KARR_NO_CLI_FALLBACK} = '';
    my $s = new_scene( seed => 1 );
    # A push URL that is another local path than the fetch URL goes through
    # the git CLI (t/529).
    my $other = "$s->{work}/pushed.git";
    system( 'git', 'clone', '-q', '--bare', $s->{origin}, $other ) == 0 or die 'git clone --bare';
    system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin', $other ) == 0
        or die 'git remote set-url --push';
    hook( "$s->{clone}/.git/hooks/pre-push", $CHATTY );

    my $r = run( $s, 'set-refs', 'refs/probe/k539', 'hello' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    is $r->{exit}, 1, 'exit 1';
    like $r->{stderr}, qr/^Failed to push refs\/probe\/k539\b/m, 'the failure is reported';
    like $r->{stderr},
        qr/^It is saved in this clone, not on the remote: run the command again once the remote takes it\.$/m,
        'the ref is not on the remote: nothing was sent';
    unlike $r->{stderr}, $CAUTIOUS, 'nothing says "may or may not"';
    is `git -C '$other' for-each-ref refs/probe`, '', 'and it is not there';
};

subtest 'what on stdout says that git talked to a remote' => sub {
    my $s   = new_scene( seed => 1 );
    my $git = App::karr::Git->new( dir => $s->{clone} );
    my $sent = sub {
        my ( $out, $status ) = @_;
        return $git->_push_was_not_sent( 'origin', { out => $out, status => $status // 256 } );
    };

    is $sent->(''), 'unsent', 'no output at all: nothing was sent (k529)';
    is $sent->("running the checks\n"), 'unsent', "a line of the hook's: nothing was sent";
    is $sent->("Done\n"), 'unsent', 'a hook that says it is done: nothing was sent';
    is $sent->("lint\t ok\n  3 files\n"), 'unsent', 'tabs and indentation that are no flag';

    is $sent->("To /srv/o.git\n!\tabc:refs/karr/config\t[remote rejected] (no)\nDone\n"), undef,
        "git's lines about a push URL: not judged";
    is $sent->("running the checks\nTo /srv/o.git\n*\tabc:refs/karr/config\t[new reference]\nDone\n"), undef,
        "the hook's line before git's: not judged";
    is $sent->("!\tabc:refs/karr/config\t[rejected] (stale info)\n"), undef,
        'a line about a ref alone: not judged';
    is $sent->("To /srv/o.git\n"), undef, 'the opening line of a push URL alone: not judged';
    is $sent->("=\tlooks like git\n"), undef,
        "a hook's line of that shape is taken for git's: the cautious reading";

    is $sent->( "running the checks\n", 128 << 8 ), undef,
        'git left with 128: the connection, not the hook';
    is $sent->( "running the checks\n", 9 ), undef, 'git was killed: not judged';
};

done_testing;
