package Sentry::Transport::Http;
use Sentry::Base 'Sentry::Transport';

use Sentry::Clock                    ();
use Sentry::Deadline                 ();
use Sentry::DSN                      ();
use Sentry::Envelope                 ();
use Sentry::Envelope::Item           ();
use Sentry::Logger                   qw(logger);
use Sentry::Runtime                  ();
use Sentry::Transport::ClientReports qw(
  INTERNAL_SDK_ERROR
  NETWORK_ERROR
  QUEUE_OVERFLOW
  RATELIMIT_BACKOFF
  SEND_ERROR
);
use List::Util                          qw(any max);
use Sentry::Transport::Connection       ();
use Sentry::Transport::Request          ();
use Sentry::Transport::Retry            ();
use Sentry::Transport::Sender::HttpTiny ();
use Sentry::Transport::Sender::Mojo     ();
use Sentry::Transport::State            ();

# Also for subclasses the application makes of it, as for integrations
Sentry::Base::unknown_arguments(__PACKAGE__, 'die');

# Sentry::Transport::Queue and Sentry::Transport::SenderProcess are loaded
# where they are used: only processes serving requests need them, not the
# sender process, which sends with this transport too and should stay small.

# The protocol: which envelopes may be sent, what responses mean, what was
# lost. Posting them is up to the senders, the only parts tied to an HTTP
# client: HTTP::Tiny, or Mojo::UserAgent in the background of a running
# Mojo::IOLoop.

use constant _SENTRY_API_VERSION => '7';

# Like sentry-python: pending discards travel with the next envelope at most
# this often, and on flush in an envelope of their own
use constant _CLIENT_REPORT_INTERVAL => 30;

use constant _DEFAULT_FLUSH_TIMEOUT => 2;

# The items attachments belong to
use constant _EVENT_TYPES =>
  { map { ($_ => 1) } qw(event transaction feedback) };

# Like sentry-ruby: Sentry usually runs close to the applications, so small
# envelopes are not worth the CPU time, which in the Mojo sender is spent
# inside the event loop
use constant _COMPRESSION_THRESHOLD => 30 * 1024;

# The servers that get a sender process without asking. Not mod_perl: its
# many workers would each pay the 15 to 25 MB of a sender process. Not
# Mojo::IOLoop, which sends in the background itself.
use constant _SENDER_PROCESS_BY_DEFAULT =>
  { map { ($_ => 1) } Sentry::Runtime::FASTCGI, Sentry::Runtime::PSGI };

has dsn => undef;

# The options of the same name (see Sentry::SDK)
has [qw(http_proxy https_proxy ca_certs)];
has http_timeout => 2;

# 0 sends envelopes uncompressed
has transport_compression_level => 6;
has send_client_reports         => 1;

# Envelopes held back while a request runs, or handed to the sender
# process and not yet sent, at most
has transport_queue_size => 100;

# Whether a process serving many requests sends in a process of its own:
# 1 under any such server, 0 never, undef (default) under the servers of
# _SENDER_PROCESS_BY_DEFAULT
has background_sender => undef;

# What the sender process may take to send what it got when it ends
has shutdown_timeout => 2;

# Whether this is the transport of a sender process
has _is_sender_process => !!0;

has _connection => sub ($self) {
  return Sentry::Transport::Connection->new(
    url => $self->_sentry_url,
    map { ($_ => $self->$_) } qw(http_proxy https_proxy ca_certs)
  );
};
has _sender => sub ($self) {
  Sentry::Transport::Sender::HttpTiny->new(
    connection => $self->_connection,
    timeout    => $self->http_timeout
  );
};
has _loop_sender => sub ($self) {
  Sentry::Transport::Sender::Mojo->new(connection => $self->_connection);
};

# Loaded here, not at compile time: the sender process gets the name from
# the worker and must not load the whole SDK
has _sentry_client => sub {
  require Sentry::SDK;
  'sentry.perl/' . Sentry::SDK->VERSION;
};
has _headers => sub ($self) {
  my @auth = (
    'Sentry sentry_version=' . _SENTRY_API_VERSION,
    'sentry_client=' . $self->_sentry_client,
    'sentry_key=' . $self->dsn->user,
  );

  my $pass = $self->dsn->pass;
  push @auth, "sentry_secret=$pass" if $pass;

  return {
    'Content-Type'  => 'application/x-sentry-envelope',
    'User-Agent'    => $self->_sentry_client,
    'X-Sentry-Auth' => join(', ', @auth),
  };
};
has _sentry_url => sub ($self) {
  my $dsn = $self->dsn;
  die 'DSN missing' unless $dsn;
  my $project_id = $dsn->project_id // die 'DSN without project id';

  return sprintf('%s://%s%s/api/%s',
    $dsn->protocol, $dsn->host_port, $dsn->path, $project_id);
};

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
    dsn => Sentry::DSN->parse($options->{dsn}),
    map { ($_ => $options->{$_}) }
      grep { defined $options->{$_} }
      qw(http_proxy https_proxy ca_certs http_timeout shutdown_timeout),
    qw(transport_compression_level send_client_reports transport_queue_size),
    qw(background_sender)
  );
}

# The transport of the sender process: sends like $config's, which is
# _sender_process_config of a transport of the worker
sub for_sender_process ($class, $config) {
  my $self = $class->new(
    dsn                => Sentry::DSN->parse($config->{dsn}),
    background_sender  => 0,
    _is_sender_process => !!1,
    _sentry_client     => $config->{sentry_client},
    map { ($_ => $config->{$_}) }
      qw(http_timeout shutdown_timeout transport_compression_level),
    qw(send_client_reports transport_queue_size)
  );

  # Resolved by the worker, whose environment may be a request's
  return $self->_connection(Sentry::Transport::Connection->new(
    url => $self->_sentry_url,
    map { ($_ => $config->{$_}) } qw(proxy ssl_options)
  ));
}

# Made once: the attributes do not change once sending started
has _sender_process_config => sub ($self) {
  my $connection = $self->_connection;
  return {
    dsn           => $self->dsn->to_string,
    sentry_client => $self->_sentry_client,
    proxy         => $connection->proxy,
    ssl_options   => $connection->ssl_options,
    map { ($_ => $self->$_) }
      qw(http_timeout shutdown_timeout transport_compression_level),
    qw(send_client_reports transport_queue_size)
  };
};

# The sender process of this process for this transport's configuration,
# if it sends in one. $start: may be made, for an envelope to send.
sub _sender_process ($self, $start = 0) {
  my $server = Sentry::Runtime->server // return undef;
  my $wanted = $self->background_sender
    // _SENDER_PROCESS_BY_DEFAULT->{$server};
  return undef if !$wanted;
  require Sentry::Transport::SenderProcess;
  return undef if !Sentry::Transport::SenderProcess->is_supported;

  my $config = $self->_sender_process_config;
  return Sentry::Transport::SenderProcess->existing($config) if !$start;

  my $process = Sentry::Transport::SenderProcess->for_config($config,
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
# $deadline (a Sentry::Deadline) if given, else as without sender (held
# back during a request).
sub _settle ($self, $process, $deadline = undef) {
  my $state = $self->_state;
  for my $lost ($process->take_lost) {
    my ($reason, $envelope) = $lost->@*;
    logger->warn(
      "Dropping @{[_describe($envelope)]}: the sender process lost it",
      __PACKAGE__);
    _record_lost($state, $reason, $envelope);
  }
  my @unsent = $process->take_unsent;
  if (defined $deadline) {
    $self->send_now($_, $deadline) for @unsent;
  } else {
    $self->_send_here(@unsent);
  }
  return;
}

sub _hand_over ($self, $process, $envelope) {
  my $state = $self->_state;
  $self->_attach_client_report($state, $envelope);
  if (my $reason = $process->send($envelope)) {
    logger->warn('Sender process busy, dropping ' . _describe($envelope),
      __PACKAGE__);
    _record_lost($state, $reason, $envelope);
  }
  $self->_settle($process);
  return;
}

# Looked up for every use: a forked child gets a state of its own
sub _state ($self) {
  return Sentry::Transport::State->for_url($self->_sentry_url);
}

sub client_reports ($self, @) {
  return $self->_state->client_reports;
}

# Until when (monotonic) this process drops traces for this Sentry on its own:
# rate limits of transactions or spans, or the backoff after network errors
sub throttled_until ($self) {
  return $self->_state->throttled_until;
}

# Like sentry-python's: unhealthy while envelopes are dropped on their way
# (rate limits, backoff) or pile up (a full queue of the sender process or
# of Mojo::IOLoop). Envelopes held back during a request do not count: how
# many a request captures says nothing about Sentry.
sub is_healthy ($self) {
  return !!1 if !$self->dsn;
  return !!0 if $self->throttled_until > Sentry::Clock::monotonic();
  my $process = $self->_sender_process;
  return !!0 if $process && !$process->is_healthy;
  return !Sentry::Transport::Sender::Mojo->is_full;
}

sub send_envelope ($self, $envelope) {
  $self->send_envelopes($envelope);
  return;
}

# While a request runs, envelopes the application would have to wait for
# are held back until it has ended (see Sentry::Transport::Queue)
sub send_envelopes ($self, @envelopes) {
  return unless $self->dsn;

  # Mojo::IOLoop sends in the background already, without another process
  my $process = !$self->_sends_in_background && $self->_sender_process(1);
  if ($process && !$process->failed) {
    $self->_hand_over($process, $_) for @envelopes;
    return;
  }
  $self->_send_here(@envelopes);
  return;
}

sub _queue () {
  require Sentry::Transport::Queue;
  return 'Sentry::Transport::Queue';
}

# Without sender process
sub _send_here ($self, @envelopes) {
  if (_queue()->is_held && !$self->_sends_in_background) {
    for my $envelope (@envelopes) {
      next if _queue()->add($self, $envelope, $self->transport_queue_size);
      logger->warn(
        'Too many envelopes held back, dropping ' . _describe($envelope),
        __PACKAGE__);
      _record_lost($self->_state, QUEUE_OVERFLOW, $envelope);
    }
    return;
  }

  $self->send_now($_) for @envelopes;
  return;
}

# A loop sender that dies here is disabled when sending
sub _sends_in_background ($self) {
  my $usable = eval { $self->_loop_sender->is_usable };
  return !!$usable;
}

# Sends without holding back, the request ending by $deadline (a
# Sentry::Deadline) at the latest. Also called by Sentry::Transport::Queue.
sub send_now ($self, $envelope, $deadline = undef) {
  for my $request ($self->_send($self->_request_for($envelope, $deadline))) {
    logger->warn(
      'Too many envelopes pending, dropping ' . $request->description,
      __PACKAGE__);
    _record_lost($self->_state, QUEUE_OVERFLOW, $request->envelope);
  }
  return;
}

# The discards reported by a lost envelope are reported with the next one
sub _record_lost ($state, $reason, $envelope) {
  my $reports = $state->client_reports;
  $reports->record_envelope($reason, $envelope);
  $reports->restore_item($_)
    for grep { $_->type eq 'client_report' } $envelope->items->@*;
  return;
}

# Returns the requests that were rejected. A loop sender failing in any
# way leaves the rest to the blocking sender.
sub _send ($self, @requests) {
  my $loop_sender = $self->_loop_sender;
  my @rejected;
  while (@requests) {
    my $request = $requests[0];
    my $sent    = eval {
      my $usable = $loop_sender->is_usable;
      push @rejected, $loop_sender->send($request->background(1)) if $usable;
      $usable;
    };
    if (!defined $sent) {
      $request->background(0);
      $loop_sender->disable("$@");
      last;
    }
    last if !$sent;
    shift @requests;
  }

  $self->_send_blocking(@requests);
  return @rejected;
}

# Waiting for an unreachable Sentry would slow down the application with
# every event; while the backoff lasts, they are dropped
sub _send_blocking ($self, @requests) {
  my $state = $self->_state;
  for my $request (@requests) {
    if ($state->backoff->is_suspended) {
      logger->log('Sentry unreachable, dropping ' . $request->description,
        __PACKAGE__);
      _record_lost($state, NETWORK_ERROR, $request->envelope);
      next;
    }
    $self->_sender->send($request);
  }
  return;
}

# The request for what may be sent of the envelope, if anything, done by
# $deadline (a Sentry::Deadline) if given
sub _request_for ($self, $envelope, $deadline) {
  my $state       = $self->_state;
  my $description = _describe($envelope);
  my $rate_limits = $state->rate_limits;

  # Client reports are never rate limited. Attachments belong to their
  # event: without it, they would only use up quota.
  my $limited = sub ($item) {
    my $category = $item->category;
    return $category ne Sentry::Envelope::Item::INTERNAL_CATEGORY
      && $rate_limits->is_limited($category);
  };
  my $event_limited
    = any { _EVENT_TYPES->{ $_->type } && $limited->($_) } $envelope->items->@*;
  for my $item ($envelope->remove_items(sub ($item) {
    $limited->($item) || ($event_limited && $item->type eq 'attachment');
  })) {
    logger->log(
      sprintf('Rate limited, dropping %s of %s', $item->type, $description),
      __PACKAGE__);
    $state->client_reports->record_item(RATELIMIT_BACKOFF, $item);
  }
  return () unless $envelope->items->@*;
  $self->_attach_client_report($state, $envelope);

  my ($body, %encoding) = $self->_encode($envelope->serialize);
  logger->log(sprintf('Sending %s (%d bytes)', $description, length $body),
    __PACKAGE__);

  return Sentry::Transport::Request->new(
    url         => $self->_sentry_url . '/envelope/',
    headers     => { $self->_headers->%*, %encoding },
    body        => $body,
    description => $description,
    envelope    => $envelope,
    deadline    => $deadline,

    retry       => $self->_retry($deadline),
    on_response => sub ($response, $request) {
      $self->_handle_response($state, $response, $request);
    },
  );
}

# Within http_timeout and the request's deadline. Longer only where the
# application does not wait for it.
sub _retry ($self, $deadline) {
  $deadline
    = Sentry::Deadline->earliest(Sentry::Deadline->after($self->http_timeout),
      $deadline);
  return $self->_is_sender_process || $self->_sends_in_background
    ? Sentry::Transport::Retry->in_background($deadline)
    : Sentry::Transport::Retry->waited($deadline);
}

sub _attach_client_report ($self, $state, $envelope, $now_or_never = 0) {
  return if !$self->send_client_reports;

  my $now = Sentry::Clock::monotonic();
  return
    if !$now_or_never && $state->reported_at > $now - _CLIENT_REPORT_INTERVAL;

  my $item = $state->client_reports->take_item or return;
  $state->reported_at($now);
  $envelope->add_item($item);
  return;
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

# Sends the pending client reports on their own, by $deadline (a
# Sentry::Deadline) if given
sub send_client_report ($self, $deadline) {
  my $envelope = Sentry::Envelope->new;
  $self->_attach_client_report($self->_state, $envelope, 1);
  $self->send_now($envelope, $deadline) if $envelope->items->@*;
  return;
}

sub _describe ($envelope) {
  my $event_id = $envelope->headers->{event_id};
  return defined $event_id ? "event $event_id" : 'envelope';
}

sub _cut_short ($request) {
  my $deadline = $request->deadline;
  return $deadline && $deadline->has_passed;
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
    _record_lost($state, INTERNAL_SDK_ERROR, $envelope);
    return;
  }

  if ($response->is_network_error) {
    _record_lost($state, NETWORK_ERROR, $envelope);

    # In the background, a timeout may only mean that the application
    # blocked the event loop for a while; a request cut short by a flush
    # timeout says nothing about Sentry either
    my $delay
      = ($request->background || _cut_short($request))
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

  # Like the official SDKs, only the server suspends sending: by rate limits
  # on any response, Retry-After on 429
  $state->rate_limits->update($response);
  $state->backoff->success;

  # Sentry counts what it rate limits itself
  if ($response->is_rate_limited) {
    logger->warn("Rate limited ($description)", __PACKAGE__);
    return;
  }

  if (!$response->is_success) {
    logger->error(
      sprintf('Sentry rejected %s: %s', $description, $response->status),
      __PACKAGE__);
    _record_lost($state, SEND_ERROR, $envelope);
  }

  # The response body is of no use; parsing it would only expose the
  # process to whatever a server or proxy in between sends
  return;
}

# Closes the connection kept open for the next envelope, e.g. before a
# server forks its workers. Envelopes sent in the background are pending on
# connections of the running event loop, which the parent does not run.
sub disconnect ($self) {
  $self->_sender->disconnect;
  if (my $process = $self->_sender_process) {
    $process->stop;
    $self->_settle($process);
  }
  return;
}

# When the connection kept for the next envelope is due to be closed, if
# one is kept, and closing it then
sub closes_at ($self) {
  return $self->_sender->closes_at;
}

sub close_idle ($self) {
  $self->_sender->close_idle;
  return;
}

# Held back envelopes first, then the client report, then whatever is
# pending in the background, all within $timeout
sub flush ($self, $timeout = undef) {
  # A timeout computed by the application may come out below 0: no waiting
  my $deadline
    = Sentry::Deadline->after(max 0, $timeout // _DEFAULT_FLUSH_TIMEOUT);
  my $drained = _queue()->drain($deadline);
  return $drained if !$self->dsn;

  # A sender that is not running is not started for the client report
  my $handed_over = 1;
  my $process     = $self->_sender_process;
  my $running     = $process && $process->is_running;
  $self->_settle($process, $deadline) if $process;
  if ($running) {
    my $report = Sentry::Envelope->new;
    $self->_attach_client_report($self->_state, $report, 1);
    $self->_hand_over($process, $report) if $report->items->@*;
    $handed_over = $process->flush($deadline);
    $self->_settle($process, $deadline);
  } elsif (!$deadline->has_passed) {
    $self->send_client_report($deadline);
  }

  my $remaining = $deadline->remaining;
  my $flushed   = $self->_loop_sender->flush($remaining);
  return !!($drained
    && $handed_over
    && $self->_sender->flush($remaining)
    && $flushed);
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Http - Sends envelopes to Sentry via HTTP

=head1 DESCRIPTION

The default L<Sentry::Transport>. It posts envelopes to the envelope
endpoint of the DSN's Sentry, honors rate limits, retries requests that
failed without response for a transient reason (L<Sentry::Transport::Retry>)
and suspends sending while Sentry fails. In processes serving many requests (see
L<Sentry::SDK/"background_sender">) it hands envelopes to a sender process
of its own (L<Sentry::Transport::SenderProcess>), inside
a running L<Mojo::IOLoop> of an application using Mojolicious it sends in
the background with L<Mojo::UserAgent>, else it sends with L<HTTP::Tiny>
and waits for the response (see L<Sentry::SDK/"SENDING">). Certificates are always verified, redirects are
not followed.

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
sending for a request (L<Sentry::Transport::Queue>), envelopes that would
be sent with L<HTTP::Tiny> are queued until the request has ended, at most
C<transport_queue_size> of them.

=head2 send_now

  $transport->send_now($envelope, $deadline);

Internal: sends the envelope without holding it back; the request ends by
C<$deadline>, a L<Sentry::Deadline>, at the latest, if given.

=head2 client_reports

The client reports of all transports of the process sending to the same
Sentry.

=head2 is_healthy

  my $healthy = $transport->is_healthy;

See L<Sentry::Transport/"is_healthy">. False while Sentry rate-limits any
category, while sending is suspended after network errors (see
L<Sentry::SDK/"SENDING">), while the sender process reported either of
them or its queue (L<Sentry::SDK/"transport_queue_size">) or socket is
full, and while L<Mojo::IOLoop> has as many requests pending as it takes.
Unlike sentry-python, only rate limits of transactions, spans or all
categories count: a limit of e.g. logs does not sample traces down that
Sentry still takes. Sending without sender process and event loop, a
slow Sentry that still answers within L<Sentry::SDK/"http_timeout"> does
not count; only its network errors do, by the backoff they cause.

=head2 throttled_until

Internal: until when, by the monotonic clock
(L<Sentry::Clock/"monotonic">), this process drops traces for this Sentry
on its own, by rate limits of transactions, spans or all categories, or by
backoff; in the past while it sends. The sender process reports it to its
worker.

=head2 for_sender_process

Internal: the transport of the sender process, sending like the worker's
transport whose configuration it gets (see
L<Sentry::Transport::SenderProcess>).

=head2 send_client_report

  $transport->send_client_report($deadline);

Internal: sends the pending client reports in an envelope of their own,
the request ending by C<$deadline>, a L<Sentry::Deadline>, if given.

=head2 disconnect

  $transport->disconnect;

Closes the connection that L<HTTP::Tiny> keeps open for the next envelope;
the next one opens a new connection. For servers forking their workers
after the SDK sent something, e.g. the Mojolicious plugin with a preforking
server: each worker would otherwise keep a copy of the parent's
connection open. A sender process of this process ends after sending what
it got; the next envelope starts a new one.

=head2 closes_at, close_idle

  my $closes_at = $transport->closes_at;
  $transport->close_idle;

Internal: when the connection kept open for the next envelope is due to
be closed, 30 seconds after its last request, by the monotonic clock
(L<Sentry::Clock/"monotonic">), or undef if none is kept; C<close_idle>
closes it once that time has come. Sending does so itself; a process
waiting for envelopes, like the sender process, calls C<close_idle> then.

=head2 flush

  my $all_sent = $transport->flush($timeout);

Within C<$timeout> seconds (default 2; below 0 is 0): sends the envelopes held back, the
pending client reports, and waits for envelopes sent in the background, see
L<Sentry::SDK/"flush">.

=cut
