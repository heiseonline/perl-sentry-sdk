package Sentry::Test::Server;
use Sentry::Internal::Base;

use Carp                         qw(croak);
use File::Temp                   ();
use IO::Select                   ();
use IO::Socket::INET             ();
use IO::Uncompress::Gunzip       qw(gunzip);
use List::Util                   qw(any);
use POSIX                        ();
use Sentry::Internal::Deadline   ();
use Sentry::Envelope             ();
use Sentry::Internal::HttpStatus qw(OK);
use Sentry::Internal::JSON       qw(decode_json encode_json);
use Sentry::Internal::Process    ();
use Sentry::Transport::Memory    ();
use Sentry::Internal::Try        qw(try_catch);
use Sentry::Internal::Value      qw(is_finite_number);
use Storable                     ();

# A Sentry in a child process, which the SDK sends to over HTTP while the
# test goes on. The child appends each request to a file, so that big
# envelopes never block it, and tells the parent through a pipe that one
# came; the parent reads the file when asked. Commands (hold, release,
# respond_with) go through another pipe and are acknowledged: a request
# sent after one returned meets the server in the new state.

use constant {
  _ACK_TIMEOUT  => 10,
  _PARENT_CHECK => 1,
  _READ_SIZE    => 65_536,
  _LENGTH_SIZE  => length pack('N', 0),
  _HEADER_END   => "\r\n\r\n",
  _MIN_STATUS   => 100,
  _MAX_STATUS   => 599,
};

use constant _RESPONSE_FIELDS => qw(status headers body);

use constant _REASONS => {
  200 => 'OK',
  400 => 'Bad Request',
  403 => 'Forbidden',
  413 => 'Content Too Large',
  429 => 'Too Many Requests',
  500 => 'Internal Server Error',
  502 => 'Bad Gateway',
  503 => 'Service Unavailable',
};

sub start ($class) {

  # Freed at once, it would stop before the test sent anything
  croak 'Keep the server start returns: freed, it stops' if !defined wantarray;
  my $listener = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 16,
    ReuseAddr => 1,
  ) or croak "Sentry::Test::Server cannot listen: $!";
  my (undef, $path) = File::Temp::tempfile(UNLINK => 1);
  pipe(my $control_reader, my $control)       or croak "Cannot pipe: $!";
  pipe(my $ack,            my $ack_writer)    or croak "Cannot pipe: $!";
  pipe(my $notify,         my $notify_writer) or croak "Cannot pipe: $!";
  $_->autoflush(1) for $control, $ack_writer;

  my $parent = $$;
  my $pid    = fork // croak "Cannot fork: $!";
  _child($parent, $listener, $control_reader, $ack_writer, $notify_writer,
    $path)
    if !$pid;
  my $port = $listener->sockport;
  _close($listener, $control_reader, $ack_writer, $notify_writer);

  # Read as long as the server lives
  open my $records, '<:raw', $path or croak "$path: $!";    ## no critic (InputOutput::RequireBriefOpen)

  return bless {
    port     => $port,
    pid      => $pid,
    owner    => Sentry::Internal::Process->id,
    control  => $control,
    ack      => $ack,
    notify   => $notify,
    records  => $records,
    offset   => 0,
    unread   => '',
    requests => [],
    closed   => [],
    store    => Sentry::Transport::Memory->new,
  }, $class;
}

sub port ($self) { $self->{port} }

sub url ($self) {
  return "http://127.0.0.1:$self->{port}";
}

sub dsn ($self) {
  return "http://public\@127.0.0.1:$self->{port}/1";
}

# Copies: what comes later must not change what the test holds
sub requests ($self) {
  return [$self->_read->{requests}->@*];
}

sub closed_connections ($self) {
  return [$self->_read->{closed}->@*];
}

sub envelopes          ($self) { [$self->_read->{store}->envelopes->@*] }
sub events             ($self) { $self->_read->{store}->events }
sub spans              ($self) { $self->_read->{store}->spans }
sub root_spans         ($self) { $self->_read->{store}->root_spans }
sub feedback           ($self) { $self->_read->{store}->feedback }
sub check_ins          ($self) { $self->_read->{store}->check_ins }
sub sessions           ($self) { $self->_read->{store}->sessions }
sub session_aggregates ($self) { $self->_read->{store}->session_aggregates }
sub logs               ($self) { $self->_read->{store}->logs }
sub metrics            ($self) { $self->_read->{store}->metrics }

sub attachments ($self, $event) {
  return $self->_read->{store}->attachments($event);
}

sub last_event ($self) {
  return $self->events->[-1];
}

sub last_root_span ($self) {
  return $self->root_spans->[-1];
}

sub exceptions ($self, @event) {
  return $self->{store}->exceptions(@event ? $event[0] : $self->last_event);
}

sub clear ($self) {
  $self->_read;
  $self->{requests} = [];
  $self->{closed}   = [];
  $self->{store}->clear;
  return $self;
}

# Waits until $count envelopes came since the last clear, at most $timeout
# seconds; returns whether they did
sub wait_for_envelopes ($self, $count, $timeout = 10) {
  croak "wait_for_envelopes needs a count, not '@{[ $count // 'undef' ]}'"
    if !defined $count || $count !~ /\A[0-9]+\z/;
  return $self->_wait(
    wait_for_envelopes => sub { $self->envelopes->@* >= $count },
    $timeout
  );
}

sub wait_until ($self, $condition, $timeout = 10) {
  croak 'wait_until needs a code reference' if ref $condition ne 'CODE';
  return $self->_wait(wait_until => $condition, $timeout);
}

# Checks the condition whenever the server tells that something came (a
# request, a closed connection), no polling; returns its true result, or
# false
sub _wait ($self, $name, $condition, $timeout) {
  croak "$name needs seconds, not '@{[ $timeout // 'undef' ]}'"
    if !is_finite_number($timeout) || $timeout < 0;
  my $until  = Sentry::Internal::Deadline->after($timeout);
  my $notify = IO::Select->new($self->{notify});
  while (1) {
    my $result = $condition->();
    return $result || !!0 if $result || $until->has_passed;
    sysread $self->{notify}, my $ignored, _READ_SIZE
      if $notify->can_read($until->remaining);
  }
}

sub hold ($self) {
  return $self->_command({ hold => !!1 });
}

sub release ($self) {
  return $self->_command({ release => !!1 });
}

# The response to the requests from now on; without arguments the default
# again, a 200 with the event's id as Sentry answers
sub respond_with ($self, %response) {
  my %known   = map  { ($_ => 1) } _RESPONSE_FIELDS;
  my @unknown = grep { !$known{$_} } sort keys %response;
  croak "respond_with takes status, headers and body, not @unknown" if @unknown;
  my $status = $response{status} // OK;
  croak "respond_with needs an HTTP status, not '$status'"
    if $status !~ /\A[0-9]{3}\z/
    || $status < _MIN_STATUS
    || $status > _MAX_STATUS;
  my $headers = $response{headers} // {};
  croak 'The headers of respond_with are a hash' if ref $headers ne 'HASH';
  for my $field (%$headers) {
    croak
      "respond_with: header names and values are bytes without line breaks, not '$field'"
      if !defined $field
      || ref $field
      || $field =~ /[\r\n]/
      || !_is_bytes($field);
  }
  croak 'The body of respond_with is bytes: encode it'
    if defined $response{body}
    && (ref $response{body} || !_is_bytes($response{body}));
  return $self->_command({ respond => { %response, status => $status } });
}

sub _is_bytes ($string) {
  return utf8::downgrade(my $copy = $string, 1);
}

sub stop ($self) {
  my $pid = $self->{pid} or return;

  # Not in children forked by the test, e.g. the SDK's sender process
  return if !Sentry::Internal::Process->owns($self->{owner});

  # Not TERM: the server inherits the test's handlers, and Debian's FCGI
  # catches SIGTERM once loaded. It has nothing to clean up.
  kill 'KILL', $pid;
  waitpid $pid, 0;
  $self->{pid} = undef;
  return;
}

sub DESTROY ($self) {
  local $@ = q{};
  local $! = 0;
  local $?;    ## no critic (Variables::RequireInitializationForLocalVars)
  $self->stop;
  return;
}

# Storable, not JSON: bodies are bytes, which JSON would turn into text
sub _command ($self, $command) {
  croak 'Sentry::Test::Server was stopped' if !$self->{pid};
  local $SIG{PIPE} = 'IGNORE';
  my $frozen = Storable::nfreeze($command);
  syswrite $self->{control}, pack('N', length $frozen) . $frozen
    or croak "Sentry::Test::Server is gone: $!";
  return $self if $self->_answered;

  # A late answer would be taken for that of the next command
  $self->stop;
  croak 'Sentry::Test::Server did not answer, and was stopped';
}

# Signals the test handles interrupt the wait, e.g. SIGCHLD once EV is
# loaded: a child of the test that ends must not fail the command
sub _answered ($self) {
  my $until  = Sentry::Internal::Deadline->after(_ACK_TIMEOUT);
  my $select = IO::Select->new($self->{ack});
  while (!$until->has_passed) {
    next if !$select->can_read($until->remaining);
    my $read = sysread $self->{ack}, my $byte, 1;
    return !!1 if $read;
    return !!0 if defined $read || !$!{EINTR};    # gone, or broken
  }
  return !!0;
}

# The records the child appended since the last read. One may be half
# written yet.
# At its own offset: processes the test forks share the handle's
sub _read ($self) {
  my $chunk;
  sysseek $self->{records}, $self->{offset}, 0 or croak "Cannot seek: $!";
  while (my $read = sysread $self->{records}, $chunk, _READ_SIZE) {
    $self->{unread} .= $chunk;
    $self->{offset} += $read;
  }
  while (length $self->{unread} >= _LENGTH_SIZE) {
    my $length = unpack 'N', $self->{unread};
    last if length $self->{unread} < _LENGTH_SIZE + $length;
    my $record = Storable::thaw(substr $self->{unread}, _LENGTH_SIZE, $length);
    substr $self->{unread}, 0, _LENGTH_SIZE + $length, '';
    my ($kind, $value) = $record->@*;
    if ($kind eq 'closed') {
      push $self->{closed}->@*, $value;
      next;
    }
    push $self->{requests}->@*, $value;
    my $envelope = _envelope($value) or next;
    $value->{envelope} = $envelope;
    $self->{store}->send_envelope($envelope);
  }
  return $self;
}

# Payloads decoded, as Sentry::Test has them; attachments stay bytes
sub _envelope ($request) {
  return undef if $request->{path} !~ m{\A/api/[0-9]+/envelope/?(?:\?|\z)};
  return try_catch(
    sub {
      my $envelope = Sentry::Envelope->parse($request->{body});
      for my $item ($envelope->items->@*) {
        next if $item->type eq 'attachment' || ref $item->payload;
        $item->payload(decode_json($item->payload));
      }
      $envelope;
    },
    sub ($error) {
      warn "Sentry::Test::Server: no valid envelope to $request->{path}: "
        . $error;
      undef;
    }
  );
}

# The child: serves until the parent stops it or is gone. Never returns,
# also not when it fails: the test's code must not run on in it.
sub _child ($parent, $listener, $control, $ack, $notify, $path) {
  local $SIG{__DIE__}  = 'DEFAULT';
  local $SIG{__WARN__} = sub { };
  local $SIG{PIPE}     = 'IGNORE';
  my $ok = eval {
    open my $records, '>>:raw', $path or die "$path: $!";    ## no critic (InputOutput::RequireBriefOpen)
    _keep_only($records, $listener, $control, $ack, $notify);
    $records->autoflush(1);
    $notify->blocking(0);
    _serve($parent, $listener, $control, $ack, $notify, $records);
    1;
  };
  POSIX::_exit($ok ? 0 : 1);
}

# Inherited descriptors (the test's output, its connections, the pipes of
# other servers and of the parent's end) would keep their peers waiting
# for EOF as long as the server lives
sub _keep_only (@handles) {
  my %keep = map { (fileno($_) => 1) } @handles;
  open STDIN,  '<', '/dev/null' or die "/dev/null: $!";
  open STDOUT, '>', '/dev/null' or die "/dev/null: $!";
  open STDERR, '>', '/dev/null' or die "/dev/null: $!";
  opendir my $dir, '/dev/fd' or return;
  my @open = grep { /\A[0-9]+\z/ && $_ > 2 && !$keep{$_} } readdir $dir;
  closedir $dir;
  POSIX::close($_) for @open;
  return;
}

sub _serve ($parent, $listener, $control, $ack, $notify, $records) {
  my $select = IO::Select->new($listener, $control);
  my (%buffer, %connection, @held, $holding, $response);
  my ($commands, $connections) = ('', 0);
  my $record = sub ($kind, $value) {
    my $frozen = Storable::nfreeze([$kind, $value]);
    print {$records} pack('N', length $frozen), $frozen
      or die "Cannot record: $!";
    syswrite $notify, '.';
  };

  while (1) {

    # Forked by the test, a process may hold the control pipe open after
    # the parent died: its parent tells
    my @ready = $select->can_read(_PARENT_CHECK);
    return if getppid != $parent;
    next   if !@ready;              # nothing yet, or interrupted by a signal

    # Commands first: they were given before the requests the test sends
    # next
    if (any { $_ == $control } @ready) {
      sysread $control, $commands, _READ_SIZE, length $commands or return;
      while (
           length $commands >= _LENGTH_SIZE
        && length $commands >= _LENGTH_SIZE + unpack 'N',
        $commands
      ) {
        my $length  = unpack 'N', $commands;
        my $command = Storable::thaw(substr $commands, _LENGTH_SIZE, $length);
        substr $commands, 0, _LENGTH_SIZE + $length, '';
        $holding  = !!1                 if $command->{hold};
        $response = $command->{respond} if exists $command->{respond};
        if ($command->{release}) {
          $holding = !!0;
          _write($_->@*) for @held;
          @held = ();
        }
        syswrite $ack, '.';
      }
    }

    for my $handle (grep { $_ != $control } @ready) {
      if ($handle == $listener) {
        my $client = $listener->accept or next;
        $select->add($client);
        $buffer{$client}     = '';
        $connection{$client} = ++$connections;
        next;
      }
      my $read = sysread $handle, $buffer{$handle}, _READ_SIZE,
        length $buffer{$handle};
      if (!$read) {
        $select->remove($handle);
        delete $buffer{$handle};
        @held = grep { $_->[0] != $handle } @held;
        $record->(closed => delete $connection{$handle});
        _close($handle);
        next;
      }
      while (my $request = _take_request(\$buffer{$handle})) {
        $record->(request => { %$request, connection => $connection{$handle} });

        my @answer = ($handle, _response_bytes($response, $request));
        $holding ? push @held, \@answer : _write(@answer);
      }
    }
  }
}

sub _close (@handles) {
  for my $handle (@handles) {
    close $handle or die "Cannot close: $!\n";
  }
  return;
}

# Whole: a big body may not fit the socket's buffer at once
sub _write ($handle, $bytes) {
  while (length $bytes) {
    my $written = syswrite $handle, $bytes;
    return if !$written;    # the client is gone
    substr $bytes, 0, $written, '';
  }
  return;
}

# The next complete request of the connection's buffer, taken from it
sub _take_request ($buffer) {
  my $end = index $$buffer, _HEADER_END;
  return undef if $end < 0;
  my ($request_line, @lines) = split /\r\n/, substr $$buffer, 0, $end;
  my ($method, $path) = split ' ', $request_line // '';
  my %headers;
  for my $line (@lines) {
    my ($name, $value) = $line =~ /\A([^:]+):[ \t]*(.*?)[ \t]*\z/ or next;
    $name = lc $name;
    $headers{$name}
      = exists $headers{$name} ? "$headers{$name}, $value" : $value;
  }

  my $start = $end + length _HEADER_END;
  my ($body, $taken)
    = lc($headers{'transfer-encoding'} // '') eq 'chunked'
    ? _chunked($buffer, $start)
    : _sized($buffer, $start, $headers{'content-length'} // 0);
  return undef if !defined $body;
  substr $$buffer, 0, $taken, '';

  # A body that is no gzip stays as it came, for the test to see
  if (lc($headers{'content-encoding'} // '') eq 'gzip') {
    my $decompressed;
    $body = $decompressed
      if gunzip(\(my $compressed = $body) => \$decompressed);
  }
  return {
    method  => $method,
    path    => $path,
    headers => \%headers,
    body    => $body
  };
}

sub _sized ($buffer, $start, $length) {
  return if length $$buffer < $start + $length;
  return (substr($$buffer, $start, $length), $start + $length);
}

sub _chunked ($buffer, $position) {
  my $body = '';
  while (1) {
    my $line_end = index $$buffer, "\r\n", $position;
    return if $line_end < 0;
    my $size = hex substr $$buffer, $position, $line_end - $position;
    $position = $line_end + 2;
    if (!$size) {

      # No trailers: the SDK sends none
      return if length $$buffer < $position + 2;
      return ($body, $position + 2);
    }
    return if length $$buffer < $position + $size + 2;
    $body .= substr $$buffer, $position, $size;
    $position += $size + 2;
  }
}

# The headers given win, but for the length, which must be the body's
sub _response_bytes ($response, $request) {
  $response //= {};
  my $status  = $response->{status} // OK;
  my %headers = map { (lc $_ => $response->{headers}{$_}) }
    keys(($response->{headers} // {})->%*);
  my $body = $response->{body} // _event_id_body($request, $status);
  $headers{'content-length'} = length $body;
  $headers{'content-type'} //= 'application/json' if length $body;
  my $head = join '',
    "HTTP/1.1 $status @{[ _REASONS->{$status} // 'Status' ]}\r\n",
    map {"$_: $headers{$_}\r\n"} sort keys %headers;
  return "$head\r\n$body";
}

# As Sentry answers an envelope
sub _event_id_body ($request, $status) {
  return '' if $status != OK;
  my ($header) = split /\n/, $request->{body} // '', 2;
  my $event_id
    = try_catch(sub { decode_json($header)->{event_id} }, sub ($) {undef});
  return encode_json(defined $event_id ? { id => $event_id } : {});
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Test::Server - A local Sentry for tests that send over HTTP

=head1 SYNOPSIS

  use Test::More;
  use Sentry::Test::Server;

  my $sentry = Sentry::Test::Server->start;

  # A program started by the test, reporting to the server
  local $ENV{SENTRY_DSN} = $sentry->dsn;
  system $^X, '-MSentry::SDK::Auto', '-e', 'die "failed\n"';

  is $sentry->last_event->{exception}{values}[-1]{value}, 'failed';
  $sentry->stop;

=head1 DESCRIPTION

For what L<Sentry::Test> leaves out, as it captures before anything is
sent: the way to Sentry. The server takes envelopes on its L</dsn> as
Sentry does, over plain HTTP, also gzip-compressed, and the test reads
them as with L<Sentry::Test>: L</events>, L</spans>, L</logs> ...
E.g. for a program the test runs, which initializes the SDK from
C<SENTRY_DSN>, or for the SDK's own sending: the background sender,
flushing at exit, retries and rate limits.

The server runs in a child process (it needs C<fork>), so that it answers
while the test's process waits for the response. It answers each request
at once with a 200, as Sentry would, or with what L</respond_with> says,
and holds responses back between L</hold> and L</release>, so that a test
controls when the SDK gets its answer instead of waiting for a time.

It needs no module beyond perl's own, Mojolicious neither.

=head1 METHODS

=head2 start

  my $sentry = Sentry::Test::Server->start;

Starts a server on a free port of 127.0.0.1. It stops when the object is
freed, or with L</stop>, and when the process that started it ends. Dies
in void context: the server would stop at once.

=head2 dsn

  Sentry::SDK->init({ dsn => $sentry->dsn });

The DSN of project 1 on the server.

=head2 url

The URL of the server, without a path, e.g. C<http://127.0.0.1:43210>.

=head2 port

The server's port.

=head2 envelopes

The L<Sentry::Envelope> objects that came, oldest first, with their
payloads decoded (attachments stay bytes), as L<Sentry::Test/"envelopes">.

=head2 events

=head2 spans

=head2 root_spans

=head2 feedback

=head2 check_ins

=head2 sessions

=head2 session_aggregates

=head2 logs

=head2 metrics

=head2 attachments

=head2 last_event

=head2 last_root_span

=head2 exceptions

Like the methods of L<Sentry::Test> by these names, of the envelopes that
came. What the SDK still holds, e.g. logs waiting for their batch or spans
waiting for their trace, has not
come yet: flush or close the client first, or end the program.

=head2 requests

  my $requests = $sentry->requests;
  # [{ method => 'POST', path => '/api/1/envelope/',
  #    headers => { 'x-sentry-auth' => 'Sentry sentry_key=public, ...', ... },
  #    body => '...', connection => 1, envelope => $envelope }]

The HTTP requests that came, oldest first: the names of the headers in
lowercase, the body uncompressed (C<content-encoding> tells whether it was
compressed), the connection it came on (connections are numbered from 1 in
the order they were accepted) and the L<Sentry::Envelope> of
L</envelopes> it carried (compare it with C<isa_ok>, or pick the
fields). Requests to the envelope endpoint that are no valid envelope are
here, without an envelope; reading them warns.

=head2 closed_connections

  my ($request) = grep { $_->{envelope} } $sentry->requests->@*;
  ok $sentry->wait_until(sub {
    grep { $_ == $request->{connection} } $sentry->closed_connections->@*;
  }), 'the worker closed its connection';

The numbers of the connections the client closed, in the order it did,
e.g. to tell whether a process kept its connection to Sentry or which
process sent what over which one.

=head2 wait_for_envelopes

  ok $sentry->wait_for_envelopes(2), 'the sender sent both';
  ok $sentry->wait_for_envelopes(2, 30);

Waits until the given number of envelopes (client reports included) came
since the last L</clear>,
at most the given seconds (10 by default), and returns whether they did.
For envelopes sent in the background, e.g. by the SDK's sender process;
returns as soon as they are there.

=head2 wait_until

  ok $sentry->wait_until(sub { $sentry->sessions->@* == 2 }, 30);

Waits until the code returns true, at most the given seconds (10 by
default), and returns that true value, or false if the time ran out. The
code is called (in scalar context) at once and whenever a request comes
or a connection is closed, not by polling: a condition on anything else,
e.g. a file, is checked again only then.

=head2 clear

  $sentry->clear;

Forgets the requests, envelopes and closed connections that came, e.g.
between the cases of a test.

=head2 hold

  $sentry->hold;

Holds back the responses to the requests that come from now on, until
L</release>: e.g. a Sentry that has not answered yet, while the test looks
at what the application does meanwhile. The requests themselves are
there at once.

Only for what another process sends (a program the test started, the
SDK's sender process): a client in the test's own process waits for the
response, at most its C<http_timeout>, before the test gets to
L</release>.

=head2 release

  $sentry->release;

Sends the responses held back, oldest first, and answers the requests to
come at once again.

=head2 respond_with

  $sentry->respond_with(status => 429, headers => { 'Retry-After' => 60 });
  $sentry->respond_with(status => 500, body => 'failed');
  $sentry->respond_with;    # as Sentry again

The response to the requests from now on: the status, headers and body
given. Without arguments, as by default: a 200 with the event's id. The
body and the headers are bytes (encode text first), headers without line
breaks.

=head2 stop

  $sentry->stop;

Stops the server. What came stays readable.

=head1 SEE ALSO

L<Sentry::Test>, L<Sentry::SDK/"SENDING">

=cut
