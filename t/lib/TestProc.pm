package TestProc;
use strict;
use warnings;
use Exporter 'import';
our @EXPORT_OK = qw( proc_state proc_running );

# k354: "is this process still running?" for tests that wait for a killed
# process to be gone. kill 0 is true for a zombie -- dead, but not yet reaped
# -- and in a container whose PID 1 is no init (docker run without --init, a
# CI runner, cpanm exec'd as PID 1) nobody reaps the orphans a killed process
# group leaves behind, so they stay zombies for the whole run. A zombie is
# gone for these tests: it runs nothing and holds nothing.

# Where the Linux process table is read; t/353 points it elsewhere to take the
# road of a host without /proc/PID/stat.
our $PROC_ROOT = '/proc';

# The state letter of $pid ('R', 'S', 'Z', ...), undef when there is no such
# process, and '?' when it is there but neither /proc nor ps tells its state.
sub proc_state {
    my ($pid) = @_;
    if ( open my $fh, '<', "$PROC_ROOT/$pid/stat" ) {
        my $line = <$fh>;
        close $fh;
        # pid (comm) S ... -- comm may hold spaces and parens, so cut at the last ")"
        return $1 if defined $line && $line =~ /\)\s+(\S)/;
        return undef;    # gone between open and read
    }
    return undef if -d "$PROC_ROOT/self" && !-e "$PROC_ROOT/$pid";
    if ( $^O ne 'MSWin32' ) {
        # k414: no ps column is known everywhere -- s= is the POSIX XSI one
        # (Solaris has no stat=), stat= the BSD and procps one. A ps that fails
        # says nothing about the process.
        for my $column (qw( s stat )) {
            my $out = `ps -o $column= -p $pid 2>/dev/null`;
            return $1 if $? == 0 && defined $out && $out =~ /^\s*([A-Za-z])/;
        }
    }
    # Only kill 0 may say "gone": EPERM means it is there and not ours.
    return '?' if kill 0, $pid;
    return $!{ESRCH} ? undef : '?';
}

# True while $pid runs; false once it is gone or only a zombie.
sub proc_running {
    my ($pid) = @_;
    my $s = proc_state($pid);
    return 0 unless defined $s;
    return $s eq 'Z' ? 0 : 1;
}

1;
