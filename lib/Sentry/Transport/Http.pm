package Sentry::Transport::Http;
use Sentry::Internal::Base 'Sentry::Transport';

use List::Util                 qw(all any max);
use Sentry::Internal::Clock    ();
use Sentry::Internal::Deadline ();
use Sentry::Options            ();
use Sentry::DSN                ();
use Sentry::Envelope           ();
use Sentry::Internal::Logger   qw(logger);
use Sentry::Internal::Runtime  ();
use Sentry::Internal::Transport::ClientReports
  qw(BUFFER_OVERFLOW QUEUE_OVERFLOW);
use Sentry::Internal::Transport::Connection         ();
use Sentry::Internal::Transport::Delivery::HttpTiny ();
use Sentry::Internal::Transport::Delivery::Mojo     ();
use Sentry::Internal::Transport::Protocol           ();

# Also for subclasses the application makes of it, as for integrations
Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'die');

# Sentry::Internal::Transport::Queue and Sentry::Internal::Transport::SenderProcess are loaded
# where they are used: only processes serving requests need them.

# Picks the way each envelope takes to Sentry: handed to the sender process,
# posted in the background of a running Mojo::IOLoop, or posted with
# HTTP::Tiny, held back while a request runs. The protocol is the same on
# every way (Sentry::Internal::Transport::Protocol): the sender process runs it as
# well, with a delivery of its own.

# logs.mdx, buffering: the logs waiting in envelopes held back, handed to
# the sender process (also those it batches) or pending in the background,
# at most. With the up to 99 the client buffers until it has a batch of
# 100, below the spec's 1000.
use constant _MAX_QUEUED_LOGS => 900;

# The servers that get a sender process without asking. Not mod_perl: its
# many workers would each pay the 15 to 25 MB of a sender process. Not
# Mojo::IOLoop, which sends in the background itself.
use constant _SENDER_PROCESS_BY_DEFAULT => {
  map { ($_ => 1) } Sentry::Internal::Runtime::FASTCGI,
  Sentry::Internal::Runtime::PSGI
};

has 'dsn';

# The options of the same name (see Sentry::SDK), their defaults those of
# Sentry::Options
has [qw(http_proxy https_proxy ca_certs)];
for my $name (qw(http_timeout transport_compression_level send_client_reports
  transport_queue_size shutdown_timeout batch_flush_interval)) {
  has $name =>
    (is => 'lazy', default => sub { Sentry::Options->default($name) });
}

sub request_timeout ($self) {
  return $self->http_timeout;
}

# Whether a process serving many requests sends in a process of its own:
# 1 under any such server, 0 never, undef (default) under the servers of
# _SENDER_PROCESS_BY_DEFAULT
has 'background_sender';

# While sending_by runs: the Sentry::Internal::Deadline sending ends by
has '_send_by';

has _connection => (
  is      => 'lazy',
  default => sub ($self) {
    return Sentry::Internal::Transport::Connection->new(
      url => $self->_sentry_url,
      map { ($_ => $self->$_) } qw(http_proxy https_proxy ca_certs)
    );
  }
);

# The deliveries (Sentry::Internal::Transport::Delivery): blocking, and in
# the background of Mojo::IOLoop. Given to the constructor by tests.
has delivery => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Transport::Delivery::HttpTiny->new(
      connection => $self->_connection,
      timeout    => $self->http_timeout
    );
  }
);
has loop_delivery => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Transport::Delivery::Mojo->new(
      connection => $self->_connection);
  }
);

has _protocol => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Transport::Protocol->new(
      dsn           => $self->dsn,
      sentry_client => $self->_sentry_client,
      (
        map { ($_ => $self->$_) }
          Sentry::Internal::Transport::Protocol::OPTIONS
      ),
      deliveries => [$self->loop_delivery, $self->delivery],
    );
  }
);

# Loaded here, not at compile time: the sender process gets the name from
# the worker and must not load the whole SDK
has _sentry_client => (
  is      => 'lazy',
  default => sub {
    require Sentry::SDK;
    'sentry.perl/' . Sentry::SDK->VERSION;
  }
);

has _sentry_url => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Transport::Protocol->url_for($self->dsn);
  }
);

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);

  # Loaded now for an https Sentry, i.e. by init in a server's parent
  # process, so that the workers it forks share it rather than each loading
  # it with its first event
  require IO::Socket::SSL if $self->dsn && $self->dsn->protocol eq 'https';
  return $self;
}

sub from_options ($class, $options) {
  return $class->new(
    dsn => $options->{dsn} && Sentry::DSN->parse($options->{dsn})->value,
    map { ($_ => $options->{$_}) }
      grep { defined $options->{$_} }
      qw(http_proxy https_proxy ca_certs http_timeout shutdown_timeout),
    qw(batch_flush_interval),
    qw(transport_compression_level send_client_reports transport_queue_size),
    qw(background_sender)
  );
}

# What the sender process needs to send like this transport (see
# Sentry::Internal::Transport::SenderProcess::Main). Made once: the attributes do not
# change once sending started.
has _sender_process_config => (
  is      => 'lazy',
  default => sub ($self) {
    my $connection = $self->_connection;
    return {
      $self->_protocol->config->%*,
      proxy       => $connection->proxy,
      ssl_options => $connection->ssl_options,
      map { ($_ => $self->$_) }
        qw(shutdown_timeout transport_queue_size batch_flush_interval),
    };
  }
);

# For tests: the sender process this transport hands envelopes to now;
# $make: also one not made yet, as for an envelope to send (not started)
sub sender_process ($self, $make = !!0) {
  return $self->_sender_process($make);
}

# The sender process of this process for this transport's configuration,
# if it sends in one. $start: may be made, for an envelope to send.
sub _sender_process ($self, $start = 0) {
  my $server = Sentry::Internal::Runtime->server // return undef;
  my $wanted = $self->background_sender
    // _SENDER_PROCESS_BY_DEFAULT->{$server};
  return undef if !$wanted;
  require Sentry::Internal::Transport::SenderProcess;
  return undef if !Sentry::Internal::Transport::SenderProcess->is_supported;

  my $config = $self->_sender_process_config;
  return Sentry::Internal::Transport::SenderProcess->existing($config)
    if !$start;

  my $process = Sentry::Internal::Transport::SenderProcess->for_config($config,
    queue_size => $self->transport_queue_size);

  # Kept alive by the sender, which outlives the transport that started it
  # (e.g. a new init with the same options). Any transport of the same
  # configuration sends alike; nothing refers back, so there is no cycle.
  if (!$process->on_pending) {
    $process->on_pending(sub ($process) {
      $self->_settle($process);
    });
  }
  return $process;
}

# Records what the sender process lost. What no sender got is sent here: by
# $deadline (a Sentry::Internal::Deadline) if given, else as without sender (held
# back during a request).
sub _settle ($self, $process) {
  my $protocol = $self->_protocol;
  for my $lost ($process->take_lost) {
    my ($reason, $envelope) = $lost->@*;
    logger->warn(
      'Dropping '
        . Sentry::Internal::Transport::Protocol->describe($envelope)
        . ': the sender process lost it',
      __PACKAGE__
    );
    $protocol->record_lost($reason, $envelope);
  }
  $self->_send_here($process->take_unsent);
  return;
}

# Returns whether the sender process took the envelope or dropped it, i.e.
# false if it is to be sent here. What the sender did not get goes by
# $deadline (a Sentry::Internal::Deadline) if given.
sub _hand_over ($self, $process, $envelope) {
  my $protocol = $self->_protocol;
  if ($process->is_usable && $self->_too_many_logs($envelope)) {
    $self->_drop_logs($envelope, 'Too many logs handed over');
    return !!1;
  }
  $protocol->add_client_report($envelope);
  my $taken = $process->send($envelope);
  if (!$taken && $process->is_usable) {
    logger->warn(
      'Sender process busy, dropping '
        . Sentry::Internal::Transport::Protocol->describe($envelope),
      __PACKAGE__
    );
    $protocol->record_lost(QUEUE_OVERFLOW, $envelope);
  }
  $self->_settle($process);
  return $taken || $process->is_usable;
}

sub client_reports ($self, @) {
  return $self->_protocol->client_reports;
}

# Until when (monotonic) this process drops traces for this Sentry on its own:
# rate limits of transactions or spans, or the backoff after network errors
sub throttled_until ($self) {
  return $self->_protocol->throttled_until;
}

# Spec: telemetry/traces/backpressure/#conditions. Unhealthy while
# envelopes are dropped on their way
# (rate limits, backoff) or pile up (a full queue of the sender process or
# of Mojo::IOLoop). Envelopes held back during a request do not count: how
# many a request captures says nothing about Sentry.
sub is_healthy ($self) {
  return !!1 if !$self->dsn;
  return !!0 if $self->throttled_until > Sentry::Internal::Clock::monotonic();
  my $process = $self->_sender_process;
  return !!0 if $process && !$process->is_healthy;
  return !$self->loop_delivery->is_full;
}

# The sender process counts the sessions items of request sessions and
# sends them every minute (see Sentry::Internal::Transport::SenderProcess::Main),
# also while this process waits for requests
sub aggregates_sessions ($self) {
  return !!0 if !$self->dsn || $self->loop_delivery->is_usable;
  my $process = $self->_sender_process(1) or return !!0;
  return $process->is_usable;
}

sub send_envelope ($self, $envelope) {
  $self->send_envelopes($envelope);
  return;
}

# While a request runs, envelopes the application would have to wait for
# are held back until it has ended (see Sentry::Internal::Transport::Queue)
sub send_envelopes ($self, @envelopes) {
  return unless $self->dsn;

  # Mojo::IOLoop sends in the background already, without another process
  my $process = !$self->loop_delivery->is_usable && $self->_sender_process(1);
  for my $envelope (@envelopes) {
    next
      if $process
      && _has_only_sessions($envelope)
      && $process->send_sessions($envelope);
    next if $process && $self->_hand_over($process, $envelope);
    $self->_send_here($envelope);
  }
  return;
}

sub _has_only_sessions ($envelope) {
  my $items = $envelope->items;
  return $items->@* && !any { $_->type ne 'sessions' } $items->@*;
}

sub _queue () {
  require Sentry::Internal::Transport::Queue;
  return 'Sentry::Internal::Transport::Queue';
}

# Without sender process
sub _send_here ($self, @envelopes) {
  for my $envelope (@envelopes) {
    my $holds = $self->_holds_back;
    if ($self->_too_many_logs($envelope)) {
      $self->_drop_logs($envelope,
        $holds ? 'Too many logs held back' : 'Too many logs pending');
      next;
    }
    if (!$holds) {

      # What a flush left for lack of time goes first, as long as the
      # request of the envelope may take
      _queue()->drain(Sentry::Internal::Deadline->after($self->http_timeout))
        if _queue()->size;
      $self->send_now($envelope);
      next;
    }
    next if _queue()->add($self, $envelope, $self->transport_queue_size);
    logger->warn(
      'Too many envelopes held back, dropping '
        . Sentry::Internal::Transport::Protocol->describe($envelope),
      __PACKAGE__
    );
    $self->_protocol->record_lost(QUEUE_OVERFLOW, $envelope);
  }
  return;
}

# Held back while a request runs, or once the time sending_by gave is up:
# they wait for the next flush (see Sentry::Internal::Transport::Queue).
# Mojo::IOLoop sends in the background, it does not hold back.
sub _holds_back ($self) {
  return !!0 if $self->loop_delivery->is_usable;
  my $send_by = $self->_send_by;
  return _queue()->is_held || !!($send_by && $send_by->has_passed);
}

# For Sentry::Client's flush: what is sent while $code runs ends by
# $deadline, a Sentry::Internal::Deadline. What it leaves no time for is
# held back like during a request.
sub sending_by ($self, $deadline, $code) {

  # Restored also if $code dies
  ## no critic (Variables::ProhibitLocalVars)
  local $self->{_send_by}
    = Sentry::Internal::Deadline->earliest($self->_send_by, $deadline);
  ## use critic
  return $code->();
}

# Whether the logs in the envelope would make too many wait in this
# process: held back, handed to the sender process or pending in the
# background of Mojo::IOLoop
sub _too_many_logs ($self, $envelope) {
  my $logs = Sentry::Internal::Transport::Protocol->logs_in($envelope)
    or return !!0;
  my $process = $self->_sender_process;
  my $waiting
    = _queue()->logs
    + ($process ? $process->logs : 0)
    + $self->_protocol->pending_logs;
  return $waiting + $logs > _MAX_QUEUED_LOGS;
}

sub _drop_logs ($self, $envelope, $why) {
  logger->warn(
    "$why, dropping "
      . Sentry::Internal::Transport::Protocol->describe($envelope),
    __PACKAGE__
  );
  $self->_protocol->record_lost(BUFFER_OVERFLOW, $envelope);
  return;
}

# Sends without holding back, the request ending by $deadline (a
# Sentry::Internal::Deadline) at the latest. Also called by Sentry::Internal::Transport::Queue.
sub send_now ($self, $envelope, $deadline = undef) {

  # In the background, no flush waits for the request
  my $send_by = $self->loop_delivery->is_usable ? undef : $self->_send_by;
  $self->_protocol->send($envelope,
    Sentry::Internal::Deadline->earliest($deadline, $send_by));
  return;
}

# Closes the connection kept open for the next envelope, e.g. before a
# server forks its workers. Envelopes sent in the background are pending on
# connections of the running event loop, which the parent does not run.
sub disconnect ($self) {
  $self->delivery->disconnect;
  if (my $process = $self->_sender_process) {
    $process->stop;
    $self->_settle($process);
  }
  return;
}

# Held back envelopes first, then the client report, then whatever is
# pending in the background, all within $timeout
sub flush ($self, $timeout = undef) {
  # A timeout computed by the application may come out below 0: no waiting
  my $deadline = Sentry::Internal::Deadline->after(max 0,
    $timeout // $self->shutdown_timeout);
  return $self->sending_by($deadline, sub { $self->_flush($deadline) });
}

sub _flush ($self, $deadline) {
  my $drained = _queue()->drain($deadline);
  return $drained if !$self->dsn;

  # A sender that is not running is not started for the client report
  my $handed_over = 1;
  my $protocol    = $self->_protocol;
  my $process     = $self->_sender_process;
  my $running     = $process && $process->is_running;
  $self->_settle($process) if $process;
  if ($running) {
    my $report = Sentry::Envelope->new;
    $protocol->add_client_report($report, 1);
    $self->_hand_over($process, $report)
      or $self->send_now($report)
      if $report->items->@*;
    $handed_over = $process->flush($deadline);
    $self->_settle($process);
  } elsif (!$deadline->has_passed) {
    $protocol->send_client_report($deadline);
  }

  # Every delivery waits, also after another one gave up
  my @flushed = map { $_->flush($deadline) } $protocol->deliveries->@*;
  return !!($drained && $handed_over && all {$_} @flushed);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Http - Sends envelopes to Sentry via HTTP

=head1 DESCRIPTION

The default L<Sentry::Transport>. It posts envelopes to the envelope
endpoint of the DSN's Sentry, honors rate limits, retries requests that
failed without response for a transient reason (C<Sentry::Internal::Transport::Retry>)
and suspends sending while Sentry fails. In processes serving many requests (see
L<Sentry::SDK/"background_sender">) it hands envelopes to a sender process
of its own (C<Sentry::Internal::Transport::SenderProcess>), inside
a running L<Mojo::IOLoop> of an application using Mojolicious it sends in
the background with L<Mojo::UserAgent>, else it sends with L<HTTP::Tiny>
and waits for the response (see L<Sentry::SDK/"SENDING">). Certificates are always verified, redirects are
not followed.

Internally, C<Sentry::Internal::Transport::Protocol> is the protocol, the same on
each of these ways, also in the sender process; the deliveries
(C<Sentry::Internal::Transport::Delivery::HttpTiny>,
C<Sentry::Internal::Transport::Delivery::Mojo>) only post its requests. This class
picks the way an envelope takes.

=head1 METHODS

=head2 new

  my $transport = Sentry::Transport::Http->new(dsn => $dsn);

C<dsn> is a L<Sentry::DSN>; C<http_proxy>, C<https_proxy>, C<ca_certs>,
C<http_timeout>, C<shutdown_timeout>, C<transport_compression_level>,
C<send_client_reports>, C<transport_queue_size> and C<background_sender>
are optional, see L<Sentry::SDK/"init">. Dies
on unknown arguments.

=head2 from_options

Creates the transport for the options of the client.

=head2 send_envelope, send_envelopes

Sends envelopes, see L<Sentry::Transport>. While a framework plugin holds
sending for a request (C<Sentry::Internal::Transport::Queue>), envelopes that would
be sent with L<HTTP::Tiny> are queued until the request has ended, at most
C<transport_queue_size> of them.

=head2 sending_by

  $transport->sending_by($deadline, sub { ... });

See L<Sentry::Transport/"sending_by">: what the code sends ends by
C<$deadline>; what it leaves no time for waits for the next flush.

=head2 send_now

  $transport->send_now($envelope, $deadline);

Internal: sends the envelope without holding it back; the request ends by
C<$deadline>, a C<Sentry::Internal::Deadline>, at the latest, if given.

=head2 request_timeout

L<Sentry::SDK/"http_timeout">, see L<Sentry::Transport/"request_timeout">.

=head2 client_reports

The client reports of all transports of the process sending with the same
DSN; with C<send_client_reports> off, they record nothing.

=head2 is_healthy

  my $healthy = $transport->is_healthy;

See L<Sentry::Transport/"is_healthy">. False while Sentry rate-limits any
category, while sending is suspended after network errors (see
L<Sentry::SDK/"SENDING">), while the sender process reported either of them
or its queue (L<Sentry::SDK/"transport_queue_size">) or socket is full, and
while L<Mojo::IOLoop> has as many requests pending as it takes. Of the rate
limits
L<backpressure|https://develop.sentry.dev/sdk/telemetry/traces/backpressure/#conditions>
checks, only those of transactions, spans or all categories count: a limit
of e.g. logs does not sample traces down that Sentry still takes. Sending
without sender process and event loop, a slow Sentry that still answers
within L<Sentry::SDK/"http_timeout"> does not count; only its network
errors do, by the backoff they cause.

=head2 aggregates_sessions

True while envelopes go to a sender process (see
L<Sentry::Transport/"aggregates_sessions">): it counts the sessions of
requests and sends them once a minute, at a flush and when the process
ends, also while the process waits for requests.

=head2 throttled_until

Internal: until when, by the monotonic clock
(C<Sentry::Internal::Clock>), this process drops traces for this Sentry
on its own, by rate limits of transactions, spans or all categories, or by
backoff; in the past while it sends. The sender process reports it to its
worker.

=head2 disconnect

  $transport->disconnect;

Closes the connection that L<HTTP::Tiny> keeps open for the next envelope;
the next one opens a new connection. For servers forking their workers
after the SDK sent something, e.g. the Mojolicious plugin with a preforking
server: each worker would otherwise keep a copy of the parent's
connection open. A sender process of this process ends after sending what
it got; the next envelope starts a new one.

=head2 flush

  my $all_sent = $transport->flush($timeout);

Within C<$timeout> seconds (default L<Sentry::SDK/"shutdown_timeout">; below
0 is 0): sends the envelopes held back, the
pending client reports, and waits for envelopes sent in the background, see
L<Sentry::SDK/"flush">.

=head1 FOR TESTS

For the SDK's own tests; not for applications.

=head2 delivery, loop_delivery

  my $transport = Sentry::Transport::Http->new(
    dsn           => $dsn,
    delivery      => $blocking,
    loop_delivery => $in_the_background,
  );

What sends the requests: blocking, and in the background of
L<Mojo::IOLoop>. Given to the constructor, or set before the transport
sends anything: it keeps those of its first use.

=head2 sender_process

  my $process = $transport->sender_process;
  my $process = $transport->sender_process(1);

The sender process the transport hands envelopes to now, if any. With a
true argument also one that is not made yet, as for an envelope to send;
made, not started.

=cut
