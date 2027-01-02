#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
BEGIN { plan skip_all => 'needs fork and a process table' if $^O eq 'MSWin32' }
use lib 't/lib';
use POSIX ();
use File::Temp qw( tempdir );
use TestProc qw( proc_state proc_running );

# k354: a process that was killed and not yet reaped is a zombie, and kill 0
# says it is there. In a container whose PID 1 is no init, a killed group's
# orphans stay zombies for good -- the liveness checks of the foundation tests
# count a zombie as gone, a process that really runs as running.

my $victim = fork // die "fork: $!";
if ( !$victim ) { sleep 60; POSIX::_exit(0) }
ok proc_running($victim), 'a sleeping process is running';
ok kill( 0, $victim ), 'kill 0 agrees';

kill 'KILL', $victim;
# The state flips to Z once the kernel has torn it down: wait for that, not
# for a guessed time. It stays a zombie because this test does not reap it yet.
my $end = time + 10;
my $s;
while ( time < $end ) {
    $s = proc_state($victim);
    last if !defined $s || $s eq 'Z';
    select undef, undef, undef, 0.02;
}
is $s, 'Z', 'killed and not reaped: a zombie';
ok kill( 0, $victim ), 'kill 0 still says it is there (the reason for the helper)';
ok !proc_running($victim), 'proc_running counts the zombie as gone';

waitpid $victim, 0;
is proc_state($victim), undef, 'reaped: no state at all';
ok !proc_running($victim), 'and not running';

ok proc_running($$), 'this very process is running';

# k414: a host without /proc/PID/stat asks ps, and its ps need not know the
# column asked for (Solaris has no stat=). Such a failure is not "no such
# process". A stand-in ps first on PATH plays each kind; it logs its calls, so
# a helper that never asked it cannot pass.
my $bin = tempdir( CLEANUP => 1 );
local $ENV{PATH} = "$bin:$ENV{PATH}";
local $TestProc::PROC_ROOT = "$bin/no-proc";

sub stand_in_ps {
    my ($body) = @_;
    unlink "$bin/calls";
    open my $fh, '>', "$bin/ps" or die "write $bin/ps: $!";
    print {$fh} "#!/bin/sh\necho \"\$*\" >> '$bin/calls'\n$body\n";
    close $fh or die "close $bin/ps: $!";
    chmod 0755, "$bin/ps" or die "chmod $bin/ps: $!";
    return;
}

my @broken = (
    [ 'a ps that exits 1'                => 'exit 1' ],
    [ 'a ps that prints usage and exits 1' => 'echo "usage: ps [-aAdeflcj]" >&2; exit 1' ],
);
for my $case (@broken) {
    my ( $name, $body ) = @$case;
    subtest $name => sub {
        stand_in_ps($body);
        my $child = fork // die "fork: $!";
        if ( !$child ) { sleep 60; POSIX::_exit(0) }

        ok proc_running($$),     'this very process is running';
        ok proc_running($child), 'a live child is running';
        ok -s "$bin/calls",      'the stand-in ps was asked';

        kill 'KILL', $child;
        waitpid $child, 0;
        is proc_state($child), undef, 'a reaped child has no state';
        ok !proc_running($child), 'and is not running';

      SKIP: {
            skip 'pid 1 is not visible here', 1 unless kill( 0, 1 ) || $!{EPERM};
            ok proc_running(1), 'pid 1, ours to signal or not, is running';
        }
    };
}

# Where ps knows only one of the two columns, that one still tells a zombie.
for my $column (qw( s stat )) {
    subtest "a ps that knows only $column=" => sub {
        stand_in_ps(qq{[ "\$2" = '$column=' ] || exit 1\necho Z});
        is proc_state($$), 'Z', 'the state it reports is taken';
        ok !proc_running($$), 'and a zombie counts as gone';
    };
}

done_testing;
