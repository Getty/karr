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
use TestDenied qw( new_scene run pushes reset_log karr_config origin_has_refs );
use App::karr::Git;

# Ticket k503: probe_push_access asked its `git push --dry-run` with the
# clone's pre-push hook in the way, so a hook that refused answered in the
# remote's place: `karr sync` in a read-only clone stayed read-only although
# access was back. The probe is karr's own question and runs no hook; a real
# push still does.

plan skip_all => 'the stand-in ssh is a shell script over POSIX paths'
    if $^O eq 'MSWin32';

# The probe asks only a real transport, so the push URL is an ssh one, and a
# stand-in ssh runs the remote command here. The fetch URL stays the local
# path. While the scene's `read-only` file exists, it refuses receive-pack the
# way a read-only key is refused.
sub ssh_scene {
    my $s = new_scene( seed => 1 );
    my $flag = path("$s->{work}/read-only");
    my $ssh  = path("$s->{work}/ssh");
    $ssh->spew_raw(<<"SSH");
#!/bin/sh
for command; do :; done
case \$command in
  git-receive-pack*)
    if [ -e '$flag' ]; then
      echo 'ERROR: The key you are authenticating with has been marked as read only.' >&2
      exit 1
    fi ;;
esac
eval "\$command"
SSH
    is system( 'git', '-C', $s->{clone}, 'remote', 'set-url', '--push', 'origin',
        "ssh://probe.invalid$s->{origin}" ), 0, 'the push URL is an ssh one';
    return ( $s, $flag, "sh '$ssh'" );
}

# A pre-push hook that appends a line per run to a file, says $says and exits
# with $exit. Returns the file.
sub pre_push_hook {
    my ( $s, $exit, $says ) = @_;
    my $runs = path("$s->{work}/pre-push.runs");
    my $hook = path("$s->{clone}/.git/hooks/pre-push");
    $hook->parent->mkpath;
    $hook->spew_raw(<<"HOOK");
#!/bin/sh
echo run >> '$runs'
echo '$says' >&2
exit $exit
HOOK
    chmod 0755, "$hook";
    return $runs;
}

sub hook_runs { return $_[0]->exists ? scalar( () = $_[0]->lines_raw ) : 0 }

my %HOOK = (
    'a counting hook' => [ 0, 'hook ran' ],
    'a refusing hook' => [ 1, 'pre-push hook says no' ],
);

for my $name ( sort keys %HOOK ) {
    for my $read_only ( 0, 1 ) {
        my $remote = $read_only ? 'the remote refuses the write' : 'the remote may be written';
        subtest "$name, $remote: the probe answers for the remote" => sub {
            my ( $s, $flag, $ssh ) = ssh_scene();
            local $ENV{GIT_SSH_COMMAND} = $ssh;
            my $runs = pre_push_hook( $s, @{ $HOOK{$name} } );
            $flag->spew_raw(q{}) if $read_only;

            my $git = App::karr::Git->new( dir => $s->{clone} );
            my $can = $git->probe_push_access;
            is $can, $read_only ? 0 : 1, $read_only ? 'denied' : 'access'
                or diag $git->last_error;
            is hook_runs($runs), 0, 'the pre-push hook did not run';
        };
    }
}

subtest 'karr sync lifts the read-only state past a refusing hook; a write runs it' => sub {
    my ( $s, $flag, $ssh ) = ssh_scene();
    local $ENV{GIT_SSH_COMMAND} = $ssh;

    $flag->spew_raw(q{});
    is run( $s, qw( create Denied ) )->{exit}, 1, 'a write is denied';
    is karr_config($s)->{'karr.readonly'}, 'denied', 'and the clone is read-only';
    $flag->remove;

    my $runs = pre_push_hook( $s, 1, 'pre-push hook says no' );
    reset_log($s);
    my $r = run( $s, 'sync' );
    diag "stderr: $r->{stderr}" if $ENV{KARR_TEST_DIAG};
    is $r->{exit}, 0, 'sync succeeds' or diag $r->{stderr};
    like $r->{stderr}, qr/Write access to 'origin' works again/, 'and says access is back';
    is karr_config($s)->{'karr.readonly'}, undef, 'the state is cleared';
    is pushes($s), 1, 'the one push was the question (precondition)';
    is hook_runs($runs), 0, 'and the hook did not run for it';

    $r = run( $s, qw( create Kept ) );
    is $r->{exit}, 1, 'the next write is stopped by the hook';
    like $r->{stderr}, qr/pre-push hook says no/, 'which is shown';
    cmp_ok hook_runs($runs), '>=', 1, 'the real push ran it';
};

subtest 'a real push runs a passing hook once' => sub {
    my ( $s, undef, $ssh ) = ssh_scene();
    local $ENV{GIT_SSH_COMMAND} = $ssh;
    my $runs = pre_push_hook( $s, 0, 'hook ran' );
    is run( $s, qw( create Two ) )->{exit}, 0, 'the write lands';
    ok origin_has_refs( $s->{origin}, 'refs/karr/tasks/2' ), 'on the remote';
    is hook_runs($runs), 1, 'and the hook ran once';
};

done_testing;
