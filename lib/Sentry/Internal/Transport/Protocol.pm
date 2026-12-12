package Sentry::Internal::Transport::Protocol;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type qw(
  ARRAY
  FLAG
  GZIP_LEVEL
  instance_of
  POSITIVE_NUMBER
  STRING
);
use List::Util                                 qw(any sum0);
use Sentry::Internal::Clock                    ();
use Sentry::DSN                                ();
use Sentry::Envelope                           ();
use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::ItemType                 ();
use Sentry::Internal::Transport::ClientReports qw(
  INTERNAL_SDK_ERROR
  NETWORK_ERROR
  QUEUE_OVERFLOW
  RATELIMIT_BACKOFF
  SEND_ERROR
);
use Sentry::Internal::Transport::ClientReports::NoOp ();
use Sentry::Internal::Transport::Request             ();
use Sentry::Internal::Transport::Retry               ();
use Sentry::Internal::Transport::State               ();
use Sentry::Internal::Try                            qw(try_catch);

# Sentry's envelope protocol, the same whichever way a request takes: what
# may be sent of an envelope (rate limits, backoff), the request for it
# (headers, compression, retries, client reports) and what its response
# means. Posting it is up to the deliveries (Sentry::Internal::Transport::Delivery),
# the only parts tied to an HTTP client.

use constant _SENTRY_API_VERSION => '7';

# What every request of the SDK to Sentry carries
use constant AUTH_HEADER => 'X-Sentry-Auth';

# Pending discards travel with the next envelope at most this often, and
# on flush in an envelope of their own
# Spec: telemetry/client-reports/#sdk-recommendations
use constant _CLIENT_REPORT_INTERVAL => 30;

# The items attachments belong to
use constant _EVENT_TYPES =>
  (Sentry::Internal::ItemType::EVENT, Sentry::Internal::ItemType::FEEDBACK);

# Sentry usually runs close to the applications, so small
# envelopes are not worth the CPU time, which in the Mojo delivery is spent
# inside the event loop
use constant _COMPRESSION_THRESHOLD => 30 * 1024;

has dsn => (required => 1, isa => instance_of('Sentry::DSN'));

# The client's name and version, e.g. sentry.perl/2.1.0
has sentry_client => (required => 1, isa => STRING);

# Sentry::Internal::Transport::Delivery objects, by preference: the first usable one
# posts a request
has deliveries => (required => 1, isa => ARRAY);

# The options of the same name (see Sentry::SDK): seconds all attempts of
# a request may take together, the gzip level (0: uncompressed), whether
# client reports are sent. Required: Sentry::Options has their defaults,
# which the sender process does not load. Validated as the options are,
# also where the sender process takes them from its worker's config.
use constant _VALIDATORS => {
  http_timeout                => POSITIVE_NUMBER,
  transport_compression_level => GZIP_LEVEL,
  send_client_reports         => FLAG,
};
use constant OPTIONS => sort keys _VALIDATORS->%*;

for my $name (OPTIONS) {
  has $name => (required => 1, isa => _VALIDATORS->{$name});
}

# The validator of an option it takes, which Sentry::Options declares alike
sub validator ($class, $name) {
  return _VALIDATORS->{$name};
}

# The endpoint the requests go to, e.g. https://o1.ingest.sentry.io/api/1
has url =>
  (is => 'lazy', default => sub ($self) { __PACKAGE__->url_for($self->dsn) });

has _headers => (
  is      => 'lazy',
  default => sub ($self) {
    my @auth = (
      'Sentry sentry_version=' . _SENTRY_API_VERSION,
      'sentry_client=' . $self->sentry_client,
      'sentry_key=' . $self->dsn->user,
    );

    my $pass = $self->dsn->pass;
    push @auth, "sentry_secret=$pass" if $pass;

    return {
      'Content-Type' => 'application/x-sentry-envelope',
      'User-Agent'   => $self->sentry_client,
      AUTH_HEADER()  => join(', ', @auth),
    };
  }
);

# Records nothing, so one serves all
my $No_client_reports = Sentry::Internal::Transport::ClientReports::NoOp->new;

# Looked up for every use: a forked child gets a state of its own
sub state ($self) {
  return Sentry::Internal::Transport::State->for_dsn($self->dsn);
}

# The discards of all protocols of the process sending with this DSN; none
# without client reports
sub client_reports ($self) {
  return $self->send_client_reports
    ? $self->state->client_reports
    : $No_client_reports;
}

# Until when (monotonic) this process drops traces for this Sentry on its
# own, see Sentry::Internal::Transport::State
sub throttled_until ($self) {
  return $self->state->throttled_until;
}

# What makes this protocol but its deliveries, as data, e.g. for the sender
# process to send alike (see from_config)
sub config ($self) {
  return {
    dsn           => $self->dsn->to_string,
    sentry_client => $self->sentry_client,
    map { ($_ => $self->$_) } OPTIONS,
  };
}

# The protocol of a config, posting with @deliveries
sub from_config ($class, $config, @deliveries) {
  return $class->new(
    dsn           => Sentry::DSN->parse($config->{dsn})->value,
    sentry_client => $config->{sentry_client},
    (map { ($_ => $config->{$_}) } grep { exists $config->{$_} } OPTIONS),
    deliveries => \@deliveries,
  );
}

sub url_for ($class, $dsn) {
  die 'DSN missing' unless $dsn;
  return sprintf('%s://%s%s/api/%s',
    $dsn->protocol, $dsn->host_port, $dsn->path, $dsn->project_id);
}

# For log messages, e.g. "event 0123..."
sub describe ($class, $envelope) {
  my $event_id = $envelope->headers->{event_id};
  return defined $event_id ? "event $event_id" : 'envelope';
}

# The logs in the envelope
sub logs_in ($class, $envelope) {
  return sum0 map { $_->headers->{item_count} // 0 }
    grep { $_->has_type(Sentry::Internal::ItemType::LOG) } $envelope->items->@*;
}

# Sends what may be sent of the envelope with the first usable delivery,
# the request ending by $deadline (a Sentry::Internal::Deadline) if given
sub send ($self, $envelope, $deadline = undef) {
  my $request = $self->_try_request_for($envelope, $deadline) or return;
  my $state   = $self->state;
  for my $delivery ($self->deliveries->@*) {
    next if !$delivery->is_usable;
    _count_pending_logs($state, $request, 1);
    return if $delivery->send($request);
    _count_pending_logs($state, $request, -1);

    # One that failed meanwhile has become unusable: the next one sends
    next if !$delivery->is_usable;
    logger->warn(
      'Too many envelopes pending, dropping ' . $request->description,
      __PACKAGE__);
    $self->record_lost(QUEUE_OVERFLOW, $request->envelope);
    return;
  }
  logger->error('No way to send ' . $request->description, __PACKAGE__);
  $self->record_lost(INTERNAL_SDK_ERROR, $request->envelope);
  return;
}

# Logs count as pending from the delivery taking their request until its
# response, which comes exactly once (see Sentry::Internal::Transport::Delivery)
sub _count_pending_logs ($state, $request, $sign) {
  my $logs = __PACKAGE__->logs_in($request->envelope) or return;
  $state->pending_logs($state->pending_logs + $sign * $logs);
  return;
}

# The logs in requests taken and not yet done, of all protocols of the
# process sending with this DSN
sub pending_logs ($self) {
  return $self->state->pending_logs;
}

# Sends the pending client reports on their own, by $deadline (a
# Sentry::Internal::Deadline) if given
sub send_client_report ($self, $deadline = undef) {
  my $envelope = Sentry::Envelope->new;
  $self->add_client_report($envelope, 1);
  $self->send($envelope, $deadline) if $envelope->items->@*;
  return;
}

# Adds the pending client reports to the envelope, if any and if due
# ($now_or_never: due now)
sub add_client_report ($self, $envelope, $now_or_never = !!0) {
  return if !$self->send_client_reports;

  my $state       = $self->state;
  my $now         = Sentry::Internal::Clock::monotonic();
  my $reported_at = $state->reported_at;
  return
       if !$now_or_never
    && defined $reported_at
    && $reported_at > $now - _CLIENT_REPORT_INTERVAL;

  my $item = $self->client_reports->take_item or return;
  $state->reported_at($now);
  $envelope->add_item($item);
  return;
}

# Records the envelope as lost. The discards a lost client report reported
# are reported with the next one.
sub record_lost ($self, $reason, $envelope) {
  $self->client_reports->record_envelope($reason, $envelope);
  $self->_restore_reports($envelope);
  return;
}

sub _restore_reports ($self, $envelope) {
  my $reports = $self->client_reports;
  $reports->restore_item($_)
    for grep { $_->has_type(Sentry::Internal::ItemType::CLIENT_REPORT) }
    $envelope->items->@*;
  return;
}

sub _is_event ($item) {
  return any { $item->has_type($_) } _EVENT_TYPES;
}

# The deliveries never die. Making the request may, e.g. serializing: the
# envelope is lost then, by a failure of the SDK
# Spec: telemetry/client-reports/#processing-failures
sub _try_request_for ($self, $envelope, $deadline) {
  my $request;
  try_catch(
    sub { $request = $self->_request_for($envelope, $deadline) },
    sub ($error) {
      logger->error(
        sprintf(
          'Sending %s failed in the SDK: %s',
          __PACKAGE__->describe($envelope),
          $error =~ s/\s+\z//r
        ),
        __PACKAGE__
      );
      $self->record_lost(INTERNAL_SDK_ERROR, $envelope);
    }
  );
  return $request;
}

# The request for what may be sent of the envelope, if anything
sub _request_for ($self, $envelope, $deadline) {
  my $state       = $self->state;
  my $description = __PACKAGE__->describe($envelope);
  my $rate_limits = $state->rate_limits;

  # Client reports are never rate limited. Attachments belong to their
  # event: without it, they would only use up quota.
  my $limited = sub ($item) {
    my $category = $item->data_category;
    return !$category->is_internal && $rate_limits->is_limited($category);
  };
  my $event_limited
    = any { _is_event($_) && $limited->($_) } $envelope->items->@*;
  for my $item ($envelope->remove_items(sub ($item) {
    $limited->($item)
      || ( $event_limited
        && $item->has_type(Sentry::Internal::ItemType::ATTACHMENT));
  })) {
    logger->log(
      sprintf('Rate limited, dropping %s of %s', $item->type, $description),
      __PACKAGE__);
    $self->client_reports->record_item(RATELIMIT_BACKOFF, $item);
  }
  return undef unless $envelope->items->@*;

  # Trying an unreachable Sentry would slow down the application with
  # every event, or let envelopes pile up in the background
  if ($state->backoff->is_suspended) {
    logger->log("Sentry unreachable, dropping $description", __PACKAGE__);
    $self->record_lost(NETWORK_ERROR, $envelope);
    return undef;
  }
  $self->add_client_report($envelope);

  my ($body, %encoding) = $self->_encode($envelope->serialize);
  logger->log(sprintf('Sending %s (%d bytes)', $description, length $body),
    __PACKAGE__);

  return Sentry::Internal::Transport::Request->new(
    url         => $self->url . '/envelope/',
    headers     => { $self->_headers->%*, %encoding },
    body        => $body,
    description => $description,
    envelope    => $envelope,
    deadline    => $deadline,

    # Where the application waits, all attempts within http_timeout. In
    # the background, others may learn meanwhile that Sentry is unreachable
    # or limits what the envelope holds: then it is lost as well.
    retry => Sentry::Internal::Transport::Retry->new(
      timeout => $self->http_timeout,
      allows  => sub () {
        !$state->backoff->is_suspended && !any { $limited->($_) }
          $envelope->items->@*;
      },
    ),
    on_response => sub ($response, $request) {
      _count_pending_logs($state, $request, -1);
      $self->_handle_response($state, $response, $request);
    },
  );
}

sub _encode ($self, $body) {
  my $level = $self->transport_compression_level;
  return $body if !$level || length $body < _COMPRESSION_THRESHOLD;

  my ($compressed, $error) = _gzip($body, $level);
  return ($compressed, 'Content-Encoding' => 'gzip') if defined $compressed;

  logger->warn("Sending uncompressed, gzip failed: $error", __PACKAGE__);
  return $body;
}

# Compress::Raw::Zlib rather than IO::Compress::Gzip, which loads several
# MB more of modules, also into the sender process. Loaded on the first
# large envelope only. Returns the compressed bytes, or undef and the error.
sub _gzip ($body, $level) {
  require Compress::Raw::Zlib;
  my ($deflate, $status) = Compress::Raw::Zlib::Deflate->new(
    -Level        => $level,
    -WindowBits   => Compress::Raw::Zlib::WANT_GZIP(),
    -AppendOutput => 1,
  );
  my $compressed = '';
  $status = $deflate->deflate($body, $compressed) if $deflate;
  $status = $deflate->flush($compressed)
    if $status == Compress::Raw::Zlib::Z_OK();
  return $status == Compress::Raw::Zlib::Z_OK()
    ? $compressed
    : (undef, "$status");
}

sub _handle_response ($self, $state, $response, $request) {

  # A request of the parent process, whose state the child must not change
  return unless $state->is_current;

  my $description = $request->description;
  my $envelope    = $request->envelope;
  logger->log(
    sprintf(
      'Sentry request for %s done: %s',
      $description, $response->description
    ),
    __PACKAGE__
  );

  # Says nothing about Sentry: neither backoff nor rate limits change. A
  # broken configuration fails every envelope alike: worth a warning, but
  # once per process.
  if ($response->is_sdk_error) {
    my $error = $response->error =~ s/\s+\z//r;
    logger->warn("Cannot send to Sentry: $error", __PACKAGE__)
      if $response->misconfigured && $state->is_first_warning($error);
    logger->log(
      sprintf('Sending %s failed in the SDK: %s', $description, $error),
      __PACKAGE__);
    $self->record_lost(INTERNAL_SDK_ERROR, $envelope);
    return;
  }

  if ($response->is_network_error) {
    $self->record_lost(NETWORK_ERROR, $envelope);

    # Neither does a failure the delivery knows to say nothing about Sentry,
    # nor a request cut short by its deadline (e.g. of flush)
    my $delay
      = ($response->inconclusive || $request->is_cut_short)
      ? undef
      : $state->backoff->failure;
    logger->warn(
      sprintf(
        'Sending %s failed: %s%s',
        $description, $response->description,
        defined $delay ? ", dropping events for ${delay}s" : ''
      ),
      __PACKAGE__
    );
    return;
  }

  # Only the server suspends sending: by rate limits on any response,
  # Retry-After on 429
  # Spec: foundations/transport/rate-limiting/#rate-limit-enforcement
  $state->rate_limits->update($response);
  $state->backoff->success;

  # Sentry counts what it rate limits itself, but not the discards a
  # report in the rejected envelope carried: they go with the next one.
  # Relay never rate limits reports, so it accepts an envelope with one;
  # a 429 for it comes from before Relay, which processed nothing.
  if ($response->is_rate_limited) {
    logger->warn("Rate limited ($description)", __PACKAGE__);
    $self->_restore_reports($envelope);
    return;
  }

  if (!$response->is_success) {
    logger->error(
      sprintf(
        'Sentry rejected %s: %s%s',
        $description, $response->status,
        $response->is_too_large ? ', larger than its size limit' : ''
      ),
      __PACKAGE__
    );
    $self->record_lost(SEND_ERROR, $envelope);
  }

  # The response body is of no use; parsing it would only expose the
  # process to whatever a server or proxy in between sends
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Protocol - Internal: Sentry's envelope protocol, whichever way requests take

=head1 SYNOPSIS

  my $protocol = Sentry::Internal::Transport::Protocol->new(
    dsn           => $dsn,
    sentry_client => 'sentry.perl/2.1.0',
    deliveries    => [$loop_delivery, $blocking_delivery],
    map { ($_ => $options->{$_}) }
      Sentry::Internal::Transport::Protocol::OPTIONS,
  );
  $protocol->send($envelope, $deadline);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The part
of L<Sentry::Transport::Http> that is the same on every way to Sentry, in
a worker as in the sender process (L<Sentry::Internal::Transport::SenderProcess>):
it drops what Sentry rate-limits (see
L<rate limiting|https://develop.sentry.dev/sdk/foundations/transport/rate-limiting/>,
per DSN) and what would go to an unreachable Sentry
(L<Sentry::Internal::Transport::Backoff>), adds the
L<client reports|https://develop.sentry.dev/sdk/telemetry/client-reports/>, makes the
request (headers, gzip, the L<Sentry::Internal::Transport::Retry> of its attempts)
and learns from its L<Sentry::Internal::Transport::Response>: rate limits, backoff,
what was lost. Every L<Sentry::Internal::Transport::Delivery> posts requests alike,
so none of this depends on whether a request is posted with L<HTTP::Tiny>
or in the background of L<Mojo::IOLoop>.

A network error suspends sending for a while (see L<Sentry::SDK/"SENDING">)
whichever delivery posted the request, unless the delivery marks it
L<inconclusive|Sentry::Internal::Transport::Response/"inconclusive"> (a timeout in an
event loop the application may have blocked) or the request was cut short
by its deadline.

=head1 METHODS

=head2 send

  $protocol->send($envelope, $deadline);

Sends what may be sent of the envelope with the first usable delivery,
the request ending by C<$deadline>, a L<Sentry::Internal::Deadline>, if given. One
that is full drops it as C<queue_overflow>; one that failed meanwhile
leaves it to the next.

=head2 send_client_report

  $protocol->send_client_report($deadline);

Sends the pending client reports in an envelope of their own.

=head2 add_client_report

  $protocol->add_client_report($envelope, $now_or_never);

Adds the pending client reports to the envelope, at most every 30
seconds, or now with C<$now_or_never>.

=head2 record_lost

  $protocol->record_lost($reason, $envelope);

Records the content of the envelope as lost, and keeps the discards of a
client report in it for the next one.

=head2 state, client_reports, throttled_until

What the process knows about the Sentry project of the DSN
(L<Sentry::Internal::Transport::State>), its client reports (which record nothing
with C<send_client_reports> off), and until when it drops traces on its
own.

=head2 logs_in

  my $count = Sentry::Internal::Transport::Protocol->logs_in($envelope);

The number of logs in the envelope.

=head2 config, from_config

  my $config   = $protocol->config;
  my $protocol = Sentry::Internal::Transport::Protocol->from_config($config, @deliveries);

What makes the protocol but its deliveries, as plain data (the DSN as
string, C<sentry_client>, the options C<http_timeout>,
C<transport_compression_level> and C<send_client_reports>), and the
protocol made of such data, posting with C<@deliveries>: how the sender
process sends like the transport of its worker.

=head2 url, url_for

  my $url = $protocol->url;
  my $url = Sentry::Internal::Transport::Protocol->url_for($dsn);

The endpoint of the DSN's Sentry project, e.g.
C<https://o1.ingest.sentry.io/api/1>. Dies without project id.

=head2 describe

  my $text = Sentry::Internal::Transport::Protocol->describe($envelope);

The envelope for log messages, e.g. C<event 0123...>.

=cut
