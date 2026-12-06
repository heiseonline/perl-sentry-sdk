package Local::LineServer;
use Sentry::Internal::Base -base;

use IO::Socket::INET ();
use POSIX            ();

# A server of a line-based protocol (FTP, SMTP) in a child process, for the
# clients' tests: greets each connection, then answers each line with what
# the handler returns for it, until it returns undef. One connection at a
# time; the handler may talk to the client itself (e.g. open an FTP data
# connection) and keeps state per connection in a hash.
#   $handler->($line, $client, \%state)

has [qw(port _pid)];

sub start ($class, $greeting, $handler) {
  my $server = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 5,
    ReuseAddr => 1,
  ) or die "Cannot listen: $!";

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {

    # A test that never stops the server does not leave it behind
    local $SIG{ALRM} = sub { POSIX::_exit(0) };
    alarm 60;
    local $SIG{PIPE} = 'IGNORE';
    _serve($server, $greeting, $handler);
    POSIX::_exit(0);
  }
  return $class->new(port => $server->sockport, _pid => $pid);
}

sub _serve ($server, $greeting, $handler) {
  while (my $client = $server->accept) {
    $client->autoflush(1);
    print {$client} $greeting;
    my %state;
    while (defined(my $line = <$client>)) {
      my $reply = $handler->($line, $client, \%state) // last;
      print {$client} $reply;
    }
    close $client;
  }
  return;
}

# Listens for a data connection, e.g. of FTP's passive mode: [socket, port]
sub listen_data ($class) {
  my $socket = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 1,
    ReuseAddr => 1,
  ) or die "Cannot listen: $!";
  return [$socket, $socket->sockport];
}

sub DESTROY ($self) {
  return if !$self->_pid;
  kill 'TERM', $self->_pid;
  waitpid $self->_pid, 0;
  return;
}

1;
