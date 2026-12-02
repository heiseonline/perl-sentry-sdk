package Local::HttpServer;
use Sentry::Base -base;

use IO::Socket::INET;
use POSIX ();
use Time::HiRes;

# A minimal HTTP server in a child process, without Mojolicious: answers
# each connection with the next of the given responses (undef: never
# answers) and reports the raw requests it got.

has [qw(port _reader _pid)];

sub start ($class, @responses) {
  my $server = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 5,
    ReuseAddr => 1,

    # A test that fails before connecting must not wait forever
    Timeout => 10,
  ) or die "Cannot listen: $!";
  pipe(my $reader, my $writer) or die "Cannot pipe: $!";

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {
    close $reader;
    _serve($server, $writer, @responses);
    close $writer;
    POSIX::_exit(0);
  }

  close $writer;
  return $class->new(port => $server->sockport, _reader => $reader,
    _pid => $pid);
}

sub _serve ($server, $writer, @responses) {
  for my $response (@responses) {
    my $client  = $server->accept or return;
    my $request = '';
    $request .= $_ while defined($_ = <$client>) && $_ ne "\r\n";
    my ($length) = $request =~ /^Content-Length:\s*(\d+)/mi;
    read($client, my $body, $length // 0);
    print {$writer} length("$request\r\n$body"), "\n$request\r\n$body";

    if (!defined $response) {
      Time::HiRes::sleep(5);
      next;
    }
    print {$client} $response;
    close $client;
  }
  return;
}

sub url ($self, $path = '/') {
  return 'http://127.0.0.1:' . $self->port . $path;
}

# Waits until the server answered all responses
sub requests ($self) {
  waitpid $self->_pid, 0;
  my $reader = $self->_reader;
  my @requests;
  while (defined(my $length = <$reader>)) {
    read($reader, my $request, $length);
    push @requests, $request;
  }
  return \@requests;
}

sub stop ($self) {
  kill 'TERM', $self->_pid;
  waitpid $self->_pid, 0;
  return;
}

1;
