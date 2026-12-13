# Serves FastCGI the way systemd socket units do: one listening unix socket
# per process (Accept=no, Backlog=1), passed as STDIN, and the process
# restarted whenever it exits, unless it keeps failing at once.
#
#   perl socket-activate.pl <name> <count> <command...>
use strict;
use warnings;

use IO::Socket::UNIX;
use POSIX qw(dup2);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(sleep);

my ($name, $count, @command) = @ARGV;
die "usage: $0 <name> <count> <command...>\n" if !@command;

umask 0111; # nginx runs as another user
my %socket;
for my $i (1 .. $count) {
  my $path = sprintf '/run/fcgi/%s-%02d.socket', $name, $i;
  unlink $path;
  $socket{$i} = IO::Socket::UNIX->new(
    Type => SOCK_STREAM,
    Local => $path,
    Listen => 1,
  ) or die "$path: $!\n";
}

my %child;
sub start {
  my ($i) = @_;
  my $pid = fork // die "fork: $!\n";
  if (!$pid) {
    dup2(fileno $socket{$i}, 0) // die "dup2: $!\n";
    exec @command or die "exec @command: $!\n";
  }
  $child{$pid} = $i;
}
start($_) for sort keys %socket;

# systemd's defaults: RestartSec=100ms, at most 5 starts in 10 seconds
my @starts;
# Like systemd, which stops a unit once its whole control group has ended:
# the processes, and what they left behind to PID 1 (e.g. the SDK's sender)
$SIG{TERM} = sub {
  kill TERM => keys %child;
  %child = ();
  1 while wait > 0;
  exit 0;
};
while ((my $pid = wait) > 0) {
  my $i = delete $child{$pid} // next;
  @starts = grep { $_ > time - 10 } @starts, time;
  if (@starts > 5) {
    kill TERM => keys %child;
    die "@command keeps exiting, giving up\n";
  }
  sleep 0.1;
  start($i);
}
