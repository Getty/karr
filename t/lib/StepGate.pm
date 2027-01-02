package StepGate;
use strict;
use warnings;

# Loaded with -MStepGate into a karr process to stop it at named points of its
# pull and its push, so that a test can step two karr processes through one
# clone in a chosen order (k515, k520). RaceBeforePush (t/lib) runs a whole
# second command at one point; this holds the process there until the test
# lets it go on, which is what an interleaving of two commands that are both
# half done needs.
#
#   KARR_TEST_GATES     the points to stop at, comma-separated
#   KARR_TEST_GATE_AT   a descriptor the process inherited, to write to
#   KARR_TEST_GATE_GO   a descriptor the process inherited, to read from
#
# At a listed point the process writes the name of the point and a newline to
# the first descriptor and reads a line from the second. Both block: there is
# no clock in it. The test reads the name -- or the end of the file, when the
# process ended without getting there -- and writes a line to let it go on. A
# test that is gone closes the descriptor, and the process dies instead of
# staying behind. Each point stops once, the first time it is passed. Without
# KARR_TEST_GATES nothing here differs from a plain karr run.
#
# Two descriptors a child inherits need a real fork: a test that uses this
# skips where $Config{d_fork} is not set.
#
# The points, in the order a writing command passes them:
#
#   fetched   the fetch of the board pull is through, nothing is decided yet
#   planned   the pull has decided what to do with every ref, nothing applied
#   pulled    the pull is through: the command is about to write
#   push      the command has written; its push has not read anything yet
#   sending   the push has read the board and the mirror; nothing is sent yet
#   sent      the remote has answered; the mirror has not followed yet
#   pushed    the push is through

use App::karr::Git;
use Fcntl qw( F_GETFD F_SETFD FD_CLOEXEC );

my %WANT = map { $_ => 1 } split /,/, $ENV{KARR_TEST_GATES} // '';
my ( $AT, $GO, %passed );

sub gate {
    my ($point) = @_;
    return unless $WANT{$point};
    return if $passed{$point}++;
    defined syswrite( $AT, "$point\n" )
        or die "StepGate: cannot announce $point: $!\n";
    my $go = readline $GO;
    die "StepGate: nobody let this process past $point\n" unless defined $go;
    return;
}

# $before and $after are point names, or code refs taking the arguments and
# returning one (or nothing, for a call that is not the one meant).
sub _wrap {
    my ( $name, $before, $after ) = @_;
    my $orig = App::karr::Git->can($name) or die "StepGate: no App::karr::Git::$name\n";
    no strict 'refs';
    no warnings 'redefine';
    *{"App::karr::Git::$name"} = sub {
        my @args = @_;
        my $point = ref $before ? $before->(@args) : $before;
        gate($point) if defined $point;
        my @out = wantarray ? $orig->(@args) : scalar $orig->(@args);
        $point = ref $after ? $after->( \@args, \@out ) : $after;
        gate($point) if defined $point;
        return wantarray ? @out : $out[0];
    };
    return;
}

if (%WANT) {
    open $AT, '>&=', $ENV{KARR_TEST_GATE_AT} // -1
        or die "StepGate: KARR_TEST_GATE_AT is no open descriptor: $!\n";
    open $GO, '<&=', $ENV{KARR_TEST_GATE_GO} // -1
        or die "StepGate: KARR_TEST_GATE_GO is no open descriptor: $!\n";
    # Not for the git processes karr starts: one of them holding the writing
    # end would keep the test from seeing this process end.
    fcntl( $_, F_SETFD, fcntl( $_, F_GETFD, 0 ) | FD_CLOEXEC ) for $AT, $GO;

    _wrap( '_fetch_refspecs', undef, sub {
        my ( $args, $out ) = @_;
        return unless $out->[0];
        return unless grep { m{\A\+?refs/karr/\*:} } @{ $args->[2] || [] };
        return 'fetched';
    } );
    _wrap( '_mirror_plan', undef, sub {
        my ($args) = @_;
        return $args->[1] eq 'refs/karr/' ? 'planned' : undef;
    } );
    _wrap( 'pull', undef, 'pulled' );
    _wrap( 'push', 'push', 'pushed' );
    _wrap( '_push_guarded', 'sending', 'sent' );
}

1;
