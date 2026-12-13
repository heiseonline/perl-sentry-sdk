package Sentry::Transport::Http;
use Sentry::Internal::Base 'Sentry::Transport';

use List::Util                                        qw(max);
use Sentry::Internal::Clock                           ();
use Sentry::Internal::Deadline                        ();
use Sentry::Options                                   ();
use Sentry::SDK::Version                              ();
use Sentry::Internal::Transport::Connection           ();
use Sentry::Internal::Transport::Delivery::HttpTiny   ();
use Sentry::Internal::Transport::Delivery::Mojo       ();
use Sentry::Internal::Transport::Protocol             ();
use Sentry::Internal::Transport::Route::EventLoop     ();
use Sentry::Internal::Transport::Route::HeldQueue     ();
use Sentry::Internal::Transport::Route::Inline        ();
use Sentry::Internal::Transport::Route::SenderProcess ();
use Sentry::Internal::Transport::Routes               ();
use Sentry::Internal::Type                            qw(instance_of);

# Also for subclasses the application makes of it, as for integrations
Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'die');

# Each envelope takes one of the routes of Sentry::Internal::Transport::Routes
# to Sentry: in the background of a running Mojo::IOLoop, handed to the
# sender process, held back while a request runs, or posted with
# HTTP::Tiny. The protocol is the same on every route
# (Sentry::Internal::Transport::Protocol): the sender process runs it as
# well, with a delivery of its own.

has dsn => (isa => instance_of('Sentry::DSN'));

# The options of the same name (see Sentry::SDK), declared, validated and
# defaulted as in Sentry::Options. background_sender: whether a process
# serving many requests sends in a process of its own, true under any such
# server, false never, undef (default) under the servers of
# Sentry::Internal::Transport::Route::SenderProcess.
for my $option (grep { $_->transport } Sentry::Options->declarations) {
  my $default = $option->default;
  has $option->name =>
    (isa => $option->validator, defined $default ? (default => $default) : ());
}

sub request_timeout ($self) {
  return $self->http_timeout;
}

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

has _sentry_client =>
  (default => sub {"sentry.perl/$Sentry::SDK::Version::VERSION"});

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
  return $class->new(dsn => $options->parsed_dsn, $options->transport_settings);
}

has _routes => (
  is      => 'lazy',
  default => sub ($self) {
    my $protocol = $self->_protocol;
    return Sentry::Internal::Transport::Routes->new(
      protocol   => $protocol,
      event_loop => Sentry::Internal::Transport::Route::EventLoop->new(
        protocol => $protocol,
        delivery => $self->loop_delivery
      ),
      sender_process =>
        Sentry::Internal::Transport::Route::SenderProcess->new(
          protocol   => $protocol,
          connection => $self->_connection,
          map { ($_ => $self->$_) }
          qw(background_sender shutdown_timeout transport_queue_size
          batch_flush_interval)
        ),
      held_queue => Sentry::Internal::Transport::Route::HeldQueue->new(
        protocol   => $protocol,
        queue_size => $self->transport_queue_size
      ),
      inline =>
        Sentry::Internal::Transport::Route::Inline->new(protocol => $protocol),
    );
  }
);

# For tests: the sender process this transport hands envelopes to now;
# $make: also one not made yet, as for an envelope to send (not started)
sub sender_process ($self, $make = !!0) {
  my $routes = $self->_routes;
  my $route  = $routes->sender_process;
  return $make ? $route->adopt($routes) : $route->existing;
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
# envelopes are dropped on their way (rate limits, backoff) or pile up (a
# full queue of the sender process or of Mojo::IOLoop). Envelopes held back
# during a request do not count: how many a request captures says nothing
# about Sentry.
sub is_healthy ($self) {
  return !!1 if !$self->dsn;
  return !!0 if $self->throttled_until > Sentry::Internal::Clock::monotonic();
  return $self->_routes->is_healthy;
}

sub aggregates_sessions ($self) {
  return !!0 if !$self->dsn;
  return $self->_routes->aggregates_sessions;
}

sub send_envelope ($self, $envelope) {
  $self->send_envelopes($envelope);
  return;
}

sub send_envelopes ($self, @envelopes) {
  return unless $self->dsn;
  $self->_routes->send(@envelopes);
  return;
}

# For Sentry::Client's flush: what is sent while $code runs ends by
# $deadline, a Sentry::Internal::Deadline. What it leaves no time for is
# held back like during a request.
sub sending_by ($self, $deadline, $code) {
  return $code->() if !$self->dsn;
  return $self->_routes->sending_by($deadline, $code);
}

# Sends without holding back, the request ending by $deadline (a
# Sentry::Internal::Deadline) at the latest
sub send_now ($self, $envelope, $deadline = undef) {
  $self->_routes->send_now($envelope, $deadline);
  return;
}

# Closes the connection kept open for the next envelope, e.g. before a
# server forks its workers. Envelopes sent in the background are pending on
# connections of the running event loop, which the parent does not run.
sub disconnect ($self) {
  $self->delivery->disconnect;
  $self->_routes->disconnect if $self->dsn;
  return;
}

# Held back envelopes first, then the client report, then whatever is
# pending in the background, all within $timeout
sub flush ($self, $timeout = undef) {
  # A timeout computed by the application may come out below 0: no waiting
  my $deadline = Sentry::Internal::Deadline->after(max 0,
    $timeout // $self->shutdown_timeout);
  # Held back envelopes are those of any transport
  if (!$self->dsn) {
    require Sentry::Internal::Transport::Queue;
    return Sentry::Internal::Transport::Queue->drain($deadline);
  }
  return $self->_routes->flush($deadline);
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
C<Sentry::Internal::Transport::Delivery::Mojo>) only post its requests.
C<Sentry::Internal::Transport::Routes> picks the way an envelope takes.

=head1 METHODS

=head2 new

  my $transport = Sentry::Transport::Http->new(dsn => $dsn);

C<dsn> is a L<Sentry::DSN>; C<http_proxy>, C<https_proxy>, C<ca_certs>,
C<http_timeout>, C<shutdown_timeout>, C<transport_compression_level>,
C<send_client_reports>, C<transport_queue_size>, C<batch_flush_interval>
and C<background_sender> are optional, with the defaults and validation of
the options of the same name (see L<Sentry::SDK/"init">). Dies on unknown
and invalid arguments. The accessors of the same names only read: a
transport keeps its configuration.

=head2 from_options

  my $transport = Sentry::Transport::Http->from_options($options);

Creates the transport for the options of the client, a L<Sentry::Options>.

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
L<Mojo::IOLoop>, given to the constructor.

=head2 sender_process

  my $process = $transport->sender_process;
  my $process = $transport->sender_process(1);

The sender process the transport hands envelopes to now, if any. With a
true argument also one that is not made yet, as for an envelope to send;
made, not started.

=cut
