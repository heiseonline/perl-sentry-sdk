package Local::HttpServer;
use Sentry::Internal::Base -base;

use File::Temp qw(tempdir);
use IO::Select;
use IO::Socket::INET;
use IO::Socket::SSL        ();
use IO::Socket::SSL::Utils qw(CERT_create PEM_cert2file PEM_key2file);
use Local::Wait            ();
use POSIX                  ();
use Time::HiRes;

# A minimal HTTP(S) server in a child process, without Mojolicious: answers
# each connection with the next of the given responses (undef: never
# answers, but goes on to the next once the client hangs up or after 5
# seconds; see also deferred() and trickled()) and reports the raw requests it
# got, and when it got each.

use constant { _NEVER => 5, _DEFER_AT_MOST => 30 };

has [qw(port _reader _got _pid _answer)];
has _deferred => (is => 'rw');
has scheme    => (is => 'rw', default => 'http');

sub start ($class, @responses) {
  return $class->_start({}, @responses);
}

# With a certificate for 127.0.0.1 by the CA in ca_file()
sub start_tls ($class, @responses) {
  my $files = _certificates();
  return $class->_start(
    {
      class           => 'IO::Socket::SSL',
      SSL_server      => 1,
      SSL_cert_file   => $files->{cert},
      SSL_key_file    => $files->{key},
      SSL_verify_mode => IO::Socket::SSL::SSL_VERIFY_NONE(),
    },
    @responses
  )->scheme('https');
}

sub ca_file ($class) {
  return _certificates()->{ca};
}

sub _certificates () {
  state $files = do {
    my $dir = tempdir(CLEANUP => 1);
    my ($ca, $ca_key)
      = CERT_create(CA => 1, subject => { CN => 'Sentry SDK test CA' });
    my ($cert, $key) = CERT_create(
      subject         => { CN => '127.0.0.1' },
      subjectAltNames => [[IP => '127.0.0.1']],
      issuer          => [$ca, $ca_key],
      purpose         => 'server',
    );
    PEM_cert2file($ca,   "$dir/ca.pem");
    PEM_cert2file($cert, "$dir/cert.pem");
    PEM_key2file($key, "$dir/key.pem");
    { ca => "$dir/ca.pem", cert => "$dir/cert.pem", key => "$dir/key.pem" };
  };
  return $files;
}

sub _start ($class, $tls, @responses) {
  my %tls          = $tls->%*;
  my $socket_class = delete $tls{class} // 'IO::Socket::INET';
  my $server       = $socket_class->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 5,
    ReuseAddr => 1,

    # A test that fails before connecting must not wait forever
    Timeout => 10,
    %tls,
  ) or die "Cannot listen: $! $IO::Socket::SSL::SSL_ERROR";
  pipe(my $reader, my $writer) or die "Cannot pipe: $!";
  pipe(my $got,    my $tell)   or die "Cannot pipe: $!";
  pipe(my $wait,   my $answer) or die "Cannot pipe: $!";
  $tell->autoflush;
  $answer->autoflush;

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {
    close $reader;
    close $got;
    close $answer;

    # A client that went away must not end the server before it recorded
    # the request
    local $SIG{PIPE} = 'IGNORE';
    _serve($server, $writer, $tell, $wait, @responses);
    close $writer;
    POSIX::_exit(0);
  }

  close $writer;
  close $tell;
  close $wait;
  return $class->new(
    port      => $server->sockport,
    _reader   => $reader,
    _got      => $got,
    _pid      => $pid,
    _answer   => $answer,
    _deferred => scalar grep { ref && $_->{deferred} } @responses,
  );
}

sub _serve ($server, $writer, $tell, $wait, @responses) {
  for my $response (@responses) {

    # A client rejecting the certificate ends the handshake, and the server
    # with it
    my $client  = $server->accept or return;
    my $request = '';
    $request .= $_ while defined($_ = <$client>) && $_ ne "\r\n";
    my ($length) = $request =~ /^Content-Length:\s*(\d+)/mi;
    my $body = '';

    # Reading nothing would wait for data on a TLS connection
    read($client, $body, $length) if $length;
    print {$tell} '.';
    my $record = length("$request\r\n$body") . "\n$request\r\n$body";

    if (!defined $response) {
      print {$writer} $record;

      _wait_for_hangup($client);
      next;
    }
    my ($parts, $pause)
      = ref $response ? $response->@{qw(parts pause)} : ([$response], 0);
    my @parts = $parts->@*;

    _wait_for_answer($wait) if ref $response && $response->{deferred};

    # The connection ends with the response: a client keeping it for the
    # next request would find it closed, when it has sent that already
    $parts[0] =~ s{\A(HTTP/1\.[01] [^\r\n]*\r\n)}{$1Connection: close\r\n}
      if !grep {/^Connection:/mi} @parts;
    while (@parts) {
      print {$client} shift @parts;
      Time::HiRes::sleep($pause) if @parts;
    }
    close $client;

    # After answering: a request bigger than the pipe's buffer blocks until
    # read
    print {$writer} $record;
  }
  return;
}

# A byte per deferred response, not the end of the pipe: children the test
# forked keep it open
sub _wait_for_answer ($wait) {
  IO::Select->new($wait)->can_read(_DEFER_AT_MOST) && sysread $wait, my $byte,
    1;
  return;
}

# Until the client closed the connection (e.g. it gave up), at most _NEVER
# seconds; what else it sends is ignored
sub _wait_for_hangup ($client) {
  my $until  = Time::HiRes::time + _NEVER;
  my $select = IO::Select->new($client);
  while ((my $left = $until - Time::HiRes::time) > 0) {
    $select->can_read($left) or return;
    my $read = sysread $client, my $ignored, 4096;
    return if defined $read ? !$read : !($!{EINTR} || $!{EAGAIN});
  }
  return;
}

# An empty 200 response
sub ok ($class) {
  return "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
}

# $response (an empty 200 one by default), sent only once answer() was
# called: e.g. a Sentry that has not answered yet while the test looks at
# what the client did meanwhile. The server reads the request first, which
# wait_for_request() tells. Answered anyway after 30 seconds, for a test
# that failed before answer().
sub deferred ($class, $response = undef) {
  return { parts => [$response // $class->ok], pause => 0, deferred => 1 };
}

# @parts with $pause seconds in between, e.g. a response that is slow as a
# whole, while each part arrives soon
sub trickled ($class, $pause, @parts) {
  return { parts => \@parts, pause => $pause };
}

# Lets the server send the deferred responses, those still to come too
sub answer ($self) {

  # The server may have ended already, e.g. stopped
  local $SIG{PIPE} = 'IGNORE';
  print { $self->_answer } '.' x $self->_deferred;
  $self->_deferred(0);
  return $self;
}

# Waits until the server has read the next request, before it answers, at
# most $timeout seconds. Returns whether it has.
sub wait_for_request ($self, $timeout = 10) {
  return !!(IO::Select->new($self->_got)->can_read($timeout)
    && sysread($self->_got, my $byte, 1));
}

sub url ($self, $path = '/') {
  return $self->scheme . '://127.0.0.1:' . $self->port . $path;
}

# Waits until the server answered all responses. Reads before waiting: the
# server blocks on requests bigger than the pipe's buffer.
sub requests ($self) {
  my $reader = $self->_reader;
  my @requests;
  while (defined(my $length = <$reader>)) {
    read($reader, my $request, $length);
    push @requests, $request;
  }
  waitpid $self->_pid, 0;
  return \@requests;
}

sub stop ($self) {
  kill 'TERM', $self->_pid;
  waitpid $self->_pid, 0;
  return;
}

# Lets the server record what it answered (it does so after the response)
# before stopping it, at most $timeout seconds. Not for requests bigger than
# the pipe's buffer, which block the server until requests() reads them.
sub finish ($self, $timeout = 5) {
  $self->stop if !Local::Wait::wait_for_exit($self->_pid, $timeout);
  return $self;
}

1;
