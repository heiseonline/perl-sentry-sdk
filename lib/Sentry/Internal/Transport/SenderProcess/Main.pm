package Sentry::Internal::Transport::SenderProcess::Main;
use Sentry::Internal::Base -base;

use IO::Select                                          ();
use List::Util                                          qw(max min);
use Scalar::Util                                        qw(weaken);
use Time::HiRes                                         ();
use Sentry::Internal::Clock                             ();
use Sentry::Internal::Deadline                          ();
use Sentry::DSN                                         ();
use Sentry::Envelope                                    ();
use Sentry::Envelope::Item                              ();
use Sentry::Internal::JSON                              qw(decode_json);
use Sentry::Internal::Logger                            qw(logger);
use Sentry::Internal::ReleaseHealth::Aggregates         ();
use Sentry::Internal::Transport::Connection             ();
use Sentry::Internal::Transport::Delivery::HttpTiny     ();
use Sentry::Internal::Transport::Protocol               ();
use Sentry::Internal::Transport::Retry                  ();
use Sentry::Internal::Transport::SenderProcess::Batches ();
use Sentry::Internal::Transport::ClientReports          qw(INTERNAL_SDK_ERROR);
use Sentry::Internal::Transport::SenderProcess::Frame   qw(
  agreed_protocol
  BATCHED
  CONFIG
  DONE
  ENVELOPE
  FLUSH
  FLUSHED
  frame
  NEWEST_PROTOCOL
  OLDEST_PROTOCOL
  parse_config
  READ_FAILED
  read_frames
  READ_SOME
  READY
  ready_payload
  SESSIONS
  THROTTLED_FOR
);
use Sentry::Internal::Try qw(try_catch);

# The sender process (see Sentry::Internal::Transport::SenderProcess): reads
# envelopes from the socket on STDIN and sends them one after the other with
# the protocol of the worker's transport (Sentry::Internal::Transport::Protocol), which
# applies rate limits, backoff and client reports, and HTTP::Tiny. It ends
# once the worker closed the socket and what it got is sent, within
# shutdown_timeout.
#
# It is also the periodic session flusher of its worker
# (https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation): the
# worker hands over the sessions items of requests as they end (SESSIONS
# messages, see Sentry::Internal::Transport::SenderProcess::Frame), this
# process counts them on and sends them once a minute, at a flush and when
# it ends. A worker without thread or event loop could not: it waits for
# its next request inside the server's accept. For the same reason it
# batches the logs and metrics the worker hands over as its requests end
# (see Sentry::Internal::Transport::SenderProcess::Batches).

has 'worker_socket';

# What it sends with, made from its worker's configuration (tests may give
# their own)
has protocol         => (is => 'rw');
has delivery         => (is => 'rw');
has shutdown_timeout => (is => 'rw', default => 0);

# Messages (see _read), oldest first
has _queue => (is => 'lazy', default => sub { [] });

has _received => (default => 0);    # envelopes
has _in       => (default => '');
has _dropped  => (default => 0);    # envelopes past shutdown_timeout

# A Sentry::Internal::Deadline passed when it did
has _socket_ended => (is => 'rw');

# Until when (monotonic), as told the worker
has _throttled => (is => 'rw', default => 0);

has _declined => (is => 'rw', default => !!0); # its worker, sharing no protocol

# Counts of request sessions not yet sent, since when (monotonic), and the
# headers (dsn, sdk) of the envelope they came in
has _sessions => (
  is      => 'lazy',
  default => sub { Sentry::Internal::ReleaseHealth::Aggregates->new }
);
has _sessions_since   => (is => 'rw');
has _sessions_headers => (is => 'rw', default => sub { {} });

# Until configured with the worker's batch_flush_interval. A worker of a
# version before batching tells none: what it hands over goes right away.
has _batches => (
  is      => 'lazy',
  default => sub {
    Sentry::Internal::Transport::SenderProcess::Batches->new(interval => 0);
  }
);

# Envelope number => its items waiting in a batch: it is done once they
# are sent
has _awaiting => (is => 'lazy', default => sub { {} });

# The versions of the protocol with its worker it speaks, the oldest
# first (see Sentry::Internal::Transport::SenderProcess::Frame); tests
# replace it for a sender of another version
sub protocols ($class) {
  return (OLDEST_PROTOCOL, NEWEST_PROTOCOL);
}

sub run ($class, $worker = undef) {

  # Started with the signals that stop servers ignored: it ends with its
  # socket (see Sentry::Internal::Transport::SenderProcess)
  local $0 = 'sentry sender' . (defined $worker ? " of $worker" : '');

  # Open as long as the process runs
  ## no critic (InputOutput::RequireBriefOpen)
  open my $socket, '+<&=', 0 or die "Cannot open the socket: $!\n";
  ## use critic
  binmode $socket;
  my $self = $class->new(worker_socket => $socket);
  try_catch(
    sub { $self->serve },
    sub ($error) {
      logger->error("The sender process failed: $error");

      # Sent: the worker counts batched envelopes as lost when this ends
      $self->_send_batches($self->_batches->take_all)
        if $self->protocol && !$self->_is_late;
    }
  );
  return;
}

# Serves its worker until it is gone, then sends what is left within
# shutdown_timeout
sub serve ($self) {
  while (1) {
    $self->_read($self->_wait);
    $self->_send_due_sessions if $self->_sessions_are_due && !$self->_is_late;
    $self->_send_batches($self->_batches->take_due)
      if $self->protocol && !$self->_is_late;
    my $message = $self->_next;
    if (!$message) {
      last                        if $self->_until;
      $self->delivery->close_idle if $self->delivery;
      next;
    }
    try_catch(
      sub { $self->_handle($message) },
      sub ($error) {
        logger->error("Handling a message failed: $error");
        $self->_tell(DONE, $message->{number})
          if $message->{type} eq ENVELOPE
          && !$self->_awaiting->{ $message->{number} };
      }
    );
    last if $self->_declined;
  }
  if ($self->protocol && !$self->_until->has_passed) {
    $self->_send_sessions;
    $self->_send_batches($self->_batches->take_all);
    $self->protocol->send_client_report($self->_until);
  }
  # A worker it declined sends them itself
  logger->warn('Dropping session counts: shutdown_timeout passed', __PACKAGE__)
    if !$self->_sessions->is_empty && !$self->_declined;
  logger->warn('Dropping logs and metrics: shutdown_timeout passed',
    __PACKAGE__)
    if !$self->_batches->is_empty;

  # Only logged: with the worker gone, nobody is left to send a client
  # report about them
  my $dropped = $self->_dropped;
  logger->warn(
    "Dropping $dropped @{[$dropped == 1 ? 'envelope' : 'envelopes']}:"
      . ' shutdown_timeout passed',
    __PACKAGE__
  ) if $dropped;
  return;
}

# Envelopes in the order they came, but those with events first: when
# Sentry is slow, e.g. at exit, errors are not left behind spans.
# Within what came between two other messages (a flush, say): the answer to
# a flush comes after all envelopes before it.
sub _next ($self) {
  my $queue = $self->_queue;
  for my $index (0 .. $#$queue) {
    my $message = $queue->[$index];
    last if $message->{type} ne ENVELOPE;
    return splice $queue->@*, $index, 1 if _has_event($message);
  }
  return shift $queue->@*;
}

# Parsed once; one that cannot be parsed fails when sent
sub _has_event ($message) {
  $message->{envelope}
    //= eval { Sentry::Envelope->parse($message->{payload}) } // 0;
  return $message->{envelope} && $message->{envelope}->has_event;
}

# Seconds to wait for messages: none while some are queued, else until the
# kept connection is due to be closed or the sessions or a batch are due,
# or for good
sub _wait ($self) {
  return 0 if $self->_queue->@* || $self->_until;
  my @due = grep {defined} ($self->delivery && $self->delivery->closes_at),
    $self->_sessions_due_at, $self->_batches->due_at;
  return undef if !@due;
  return max(0, min(@due) - Sentry::Internal::Clock::monotonic());
}

sub _sessions_due_at ($self) {
  my $since = $self->_sessions_since // return undef;
  return $since + Sentry::Internal::ReleaseHealth::Aggregates::INTERVAL;
}

sub _sessions_are_due ($self) {
  my $due_at = $self->_sessions_due_at // return !!0;
  return $due_at <= Sentry::Internal::Clock::monotonic();
}

# Takes the sessions items out of the envelope, counted until they are due.
# One that cannot be read is dropped, not the rest of the envelope.
sub _keep_sessions ($self, $envelope) {
  my @items = $envelope->remove_items(sub ($item) { $item->type eq 'sessions' })
    or return;
  for my $item (@items) {
    try_catch(
      sub {
        my $payload = $item->payload;
        $self->_sessions->add_payload(
          ref $payload ? $payload : decode_json($payload));
      },
      sub ($error) { logger->error("Dropping malformed sessions: $error") }
    );
  }
  $self->_sessions_since(Sentry::Internal::Clock::monotonic())
    if !defined $self->_sessions_since && !$self->_sessions->is_empty;
  my $headers = $envelope->headers;
  $self->_sessions_headers({
    map { exists $headers->{$_} ? ($_ => $headers->{$_}) : () } qw(dsn sdk)
  });
  return;
}

# A SESSIONS message: counted as it is read, behind no envelope being sent
sub _take_sessions ($self, $bytes) {
  try_catch(
    sub { $self->_keep_sessions(Sentry::Envelope->parse($bytes)) },
    sub ($error) { logger->error("Dropping malformed sessions: $error") }
  );
  return;
}

# Sent while waiting: the next counts are a minute away, so no connection
# is kept for them unless envelopes wait to be sent
sub _send_due_sessions ($self) {
  $self->_send_sessions;
  $self->delivery->disconnect if $self->delivery && !$self->_queue->@*;
  return;
}

sub _send_sessions ($self) {
  my $sessions = $self->_sessions;
  return if $sessions->is_empty;
  my $envelope
    = Sentry::Envelope->new(headers => { $self->_sessions_headers->%* });
  $envelope->add_item(
    Sentry::Envelope::Item->new(type => 'sessions', payload => $_))
    for $sessions->payloads;
  $sessions->clear;
  $self->_sessions_since(undef);
  try_catch(
    sub { $self->protocol->send($envelope, $self->_until) },
    sub ($error) { logger->error("Sending sessions failed: $error") }
  );
  return;
}

# Sends the envelope of the message, keeping its logs and metrics in
# their batches, then the full batches. Returns how many it kept.
sub _take ($self, $message) {
  my $number = $message->{number};
  my ($envelope, $kept, @broken) = (undef, 0);
  try_catch(
    sub {
      $envelope
        = $message->{envelope} || Sentry::Envelope->parse($message->{payload});
      $self->_keep_sessions($envelope);
      ($kept, @broken) = $self->_batches->take_from($envelope, $number);
    },
    sub ($error) { logger->error("Reading an envelope failed: $error") }
  );
  $self->_awaiting->{$number} += $kept if $kept;
  $self->protocol->record_lost(INTERNAL_SDK_ERROR,
    Sentry::Envelope->new(items => \@broken))
    if @broken;
  try_catch(
    sub { $self->protocol->send($envelope, $self->_until) },
    sub ($error) { logger->error("Sending an envelope failed: $error") }
  ) if $envelope && $envelope->items->@*;
  $self->_send_batches($self->_batches->take_full);
  return $kept;
}

# Each batch on its own: one failing loses no other. The envelopes whose
# items it held are done once none waits anymore.
sub _send_batches ($self, @batches) {
  my $awaiting = $self->_awaiting;
  for my $batch (@batches) {
    try_catch(
      sub { $self->protocol->send($batch->{envelope}, $self->_until) },
      sub ($error) { logger->error("Sending a batch failed: $error") }
    );
    for my $number ($batch->{numbers}->@*) {
      next if --$awaiting->{$number} > 0;
      delete $awaiting->{$number};
      $self->_tell(DONE, $number);
    }
  }
  return;
}

# Reads what is there, waiting $wait seconds (undef: for good) for the first
sub _read ($self, $wait) {
  return if $self->_until;
  my $select = IO::Select->new($self->worker_socket);
  while ($select->can_read($wait)) {
    $wait = 0;
    my ($read, @frames) = read_frames($self->worker_socket, \$self->{_in});
    if ($read ne READ_SOME) {

      # The worker ended without reading all acknowledgements: it is gone
      # all the same
      logger->error("Reading envelopes failed: $!", __PACKAGE__)
        if $read eq READ_FAILED && !$!{ECONNRESET};
      $self->_socket_ended(Sentry::Internal::Deadline->after(0));

      # A worker that stopped it before it was ready reads its READY, if
      # anything: what it cannot take now is dropped, not waited for
      $self->worker_socket->blocking(0);
      return;
    }
    for my $frame (@frames) {
      my ($type, $payload) = $frame->@*;
      if ($type eq SESSIONS) {
        $self->_take_sessions($payload);
        next;
      }
      push $self->_queue->@*,
        {
          type    => $type,
          payload => $payload,
          $type eq ENVELOPE ? (number => ++$self->{_received}) : (),
        };
    }
  }
  return;
}

sub _handle ($self, $message) {
  my ($type, $payload) = $message->@{qw(type payload)};
  if ($type eq CONFIG) {
    my ($config, $theirs) = parse_config($payload);
    my @ours     = $self->protocols;
    my $protocol = agreed_protocol(\@ours, $theirs);
    if (!defined $protocol) {
      $self->_declined(!!1);

      # A worker of protocol 0 would take any ready for its own: it learns
      # from the end of the socket
      $self->_tell(READY, ready_payload($$, undef, @ours)) if $theirs->[1];
      return;
    }
    $self->_configure($config);
    $self->_tell(READY, ready_payload($$, $protocol, @ours));
    return;
  }

  if ($type eq ENVELOPE) {
    my $number = $message->{number};
    my $late   = $self->_is_late;
    $self->{_dropped}++ if $late;
    my $kept = $late ? 0 : $self->_take($message);
    $self->_tell_throttling;

    # Done already if full batches took all it kept
    $self->_tell($self->_awaiting->{$number} ? BATCHED : DONE, $number)
      if !$kept || $self->_awaiting->{$number};
    return;
  }

  # The worker waits until its deadline, the requests do not: what they
  # send is not lost when the worker gives up
  if ($type eq FLUSH) {
    if (!$self->_is_late) {
      $self->_send_sessions;
      $self->_send_batches($self->_batches->take_all);
      $self->protocol->send_client_report($self->_until);
    }
    $self->_tell_throttling;
    $self->_tell(FLUSHED, $payload);
  }
  return;
}

# Only the worker samples traces: it sends fewer while this process
# drops envelopes (see Sentry::Internal::Client::Backpressure). Told on
# change only, not with every envelope, as the seconds left: the worker's
# monotonic clock need not be this one's.
sub _tell_throttling ($self) {
  my $until = 0+ sprintf '%.3f', $self->protocol->throttled_until;
  return if $until == $self->_throttled;
  $self->_throttled($until);
  $self->_tell(THROTTLED_FOR, 0+ sprintf '%.3f',
    max 0, $until - Sentry::Internal::Clock::monotonic());
  return;
}

# Sends like the transport whose config it got (see
# Sentry::Internal::Transport::Route::SenderProcess). The proxy and the
# certificates were resolved by the worker, whose environment may
# be a request's.
sub _configure ($self, $config) {
  weaken(my $weak = $self);
  my $delivery = Sentry::Internal::Transport::Delivery::HttpTiny->new(
    waited     => !!0,
    timeout    => $config->{http_timeout},
    on_pause   => sub ($seconds) { $weak->pause($seconds) },
    connection => Sentry::Internal::Transport::Connection->new(
      url => Sentry::Internal::Transport::Protocol->url_for(
        Sentry::DSN->parse($config->{dsn})->value
      ),
      map { ($_ => $config->{$_}) } qw(proxy ssl_options)
    ),
  );
  $self->delivery($delivery)
    ->protocol(
      Sentry::Internal::Transport::Protocol->from_config($config, $delivery));
  $self->shutdown_timeout($config->{shutdown_timeout});
  $self->_batches->interval($config->{batch_flush_interval})
    if defined $config->{batch_flush_interval};
  return;
}

# Between the attempts of a request: reads what the worker sends
# meanwhile, so that its end is noticed. Returns the
# Sentry::Internal::Deadline the request is to be done by then:
# shutdown_timeout after it, or now if that leaves no time for the next
# attempt; sleeping until then would leave none for the sessions and the
# client report either.
sub pause ($self, $seconds) {
  my $end = Sentry::Internal::Deadline->after($seconds);
  $self->_read($end->remaining) while !$self->_until && !$end->has_passed;
  my $until = $self->_until // return undef;
  return Sentry::Internal::Deadline->after(0)
    if $end->remaining + Sentry::Internal::Transport::Retry::MIN_ATTEMPT
    > $until->remaining;
  Time::HiRes::sleep($end->remaining);
  return $until;
}

# The Sentry::Internal::Deadline to be done by once the socket ended. The
# configuration comes first, so its shutdown_timeout is known by then, also
# if the socket ended right after it.
sub _until ($self) {
  my $ended_at = $self->_socket_ended // return undef;
  return $ended_at->extended_by($self->shutdown_timeout);
}

sub _is_late ($self) {
  my $until = $self->_until;
  return $until && $until->has_passed;
}

# The worker may be gone
sub _tell ($self, $type, $payload = '') {
  syswrite $self->worker_socket, frame($type, $payload);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess::Main - Internal: the sender process

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::SenderProcess>.

=head1 FOR TESTS

  my $sender = Sentry::Internal::Transport::SenderProcess::Main->new(
    worker_socket    => $socket,
    protocol         => $protocol,
    delivery         => $delivery,
    shutdown_timeout => 5,
  );
  $sender->serve;

C<run> serves the worker on STDIN. A test can serve a socket of its own
with C<serve>, sending with a protocol and delivery of its own instead of
those the worker's configuration makes. C<pause> is what the delivery
calls between the attempts of a request. C<protocols> are the versions of
the protocol with the worker it speaks, which a test replaces for a sender
of another version.

=cut
