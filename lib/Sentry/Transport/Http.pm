package Sentry::Transport::Http;
use Sentry::Base 'Sentry::Transport';

use Sentry::DSN    ();
use Sentry::Logger qw(logger);
use Sentry::SDK    ();
use Sentry::Transport::ClientReports
  qw(NETWORK_ERROR QUEUE_OVERFLOW RATELIMIT_BACKOFF SEND_ERROR);
use Sentry::Transport::Connection       ();
use Sentry::Transport::Request          ();
use Sentry::Transport::Sender::HttpTiny ();
use Sentry::Transport::Sender::Mojo     ();
use Sentry::Transport::State            ();
use Sentry::Util                        qw(reject_unknown_attributes);

# The protocol: which envelopes may be sent, what responses mean, what was
# lost. Posting them is up to the senders, the only parts tied to an HTTP
# client: HTTP::Tiny, or Mojo::UserAgent in the background of a running
# Mojo::IOLoop.

use constant _SENTRY_API_VERSION => '7';

has dsn => undef;

# The options of the same name (see Sentry::SDK)
has [qw(http_proxy https_proxy ca_certs)];

has _connection => sub ($self) {
  return Sentry::Transport::Connection->new(
    url => $self->_sentry_url,
    map { ($_ => $self->$_) } qw(http_proxy https_proxy ca_certs)
  );
};
has _sender => sub ($self) {
  Sentry::Transport::Sender::HttpTiny->new(connection => $self->_connection);
};
has _loop_sender => sub ($self) {
  Sentry::Transport::Sender::Mojo->new(connection => $self->_connection);
};

has _sentry_client => sub { 'sentry.perl/' . Sentry::SDK->VERSION };
has _headers       => sub ($self) {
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

  return sprintf('%s://%s%s/api/%d',
    $dsn->protocol, $dsn->host_port, $dsn->path, $dsn->project_id);
};

sub new ($class, @args) {
  return reject_unknown_attributes($class->SUPER::new(@args));
}

sub from_options ($class, $options) {
  return $class->new(
    dsn => Sentry::DSN->parse($options->{dsn}),
    map { ($_ => $options->{$_}) }
      grep { defined $options->{$_} } qw(http_proxy https_proxy ca_certs)
  );
}

# Looked up for every use: a forked child gets a state of its own
sub _state ($self) {
  return Sentry::Transport::State->for_url($self->_sentry_url);
}

sub client_reports ($self, @) {
  return $self->_state->client_reports;
}

sub send_envelope ($self, $envelope) {
  $self->send_envelopes($envelope);
  return;
}

sub send_envelopes ($self, @envelopes) {
  return unless $self->dsn;

  my @requests = map { $self->_request_for($_) } @envelopes;
  for my $request ($self->_send(@requests)) {
    logger->warn(
      'Too many envelopes pending, dropping ' . $request->description,
      __PACKAGE__);
    $self->record_lost_envelope(QUEUE_OVERFLOW, $request->envelope);
  }
  return;
}

# Returns the requests that were rejected. A loop sender failing in any
# way leaves the rest to the blocking sender.
sub _send ($self, @requests) {
  my $loop_sender = $self->_loop_sender;
  my @rejected;
  while (@requests) {
    my $sent = eval {
      my $usable = $loop_sender->is_usable;
      push @rejected, $loop_sender->send($requests[0]) if $usable;
      $usable;
    };
    if (!defined $sent) {
      $loop_sender->disable("$@");
      last;
    }
    last if !$sent;
    shift @requests;
  }

  return @rejected, $self->_sender->send(@requests);
}

# The request for what may be sent of the envelope, if anything
sub _request_for ($self, $envelope) {
  my $state       = $self->_state;
  my $description = _describe($envelope);

  # A Sentry that is down must not be flooded with requests that are going
  # to fail anyway
  if ($state->backoff->is_suspended) {
    logger->log("Sentry unavailable, dropping $description", __PACKAGE__);
    $state->client_reports->record_envelope(RATELIMIT_BACKOFF, $envelope);
    return ();
  }

  my $rate_limits = $state->rate_limits;
  for my $item ($envelope->remove_items(sub ($item) {
    $rate_limits->is_limited($item->category);
  })) {
    logger->log(
      sprintf('Rate limited, dropping %s of %s', $item->type, $description),
      __PACKAGE__);
    $state->client_reports->record_item(RATELIMIT_BACKOFF, $item);
  }
  return () unless $envelope->items->@*;

  my $body = $envelope->serialize;
  logger->log(sprintf('Sending %s (%d bytes)', $description, length $body),
    __PACKAGE__);

  return Sentry::Transport::Request->new(
    url         => $self->_sentry_url . '/envelope/',
    headers     => $self->_headers,
    body        => $body,
    description => $description,
    envelope    => $envelope,
    on_response => sub ($response) {
      $self->_handle_response($state, $envelope, $description, $response);
    },
  );
}

sub _describe ($envelope) {
  my $event_id = $envelope->headers->{event_id};
  return defined $event_id ? "event $event_id" : 'envelope';
}

sub _handle_response ($self, $state, $envelope, $description, $response) {

  # A request of the parent process, whose state the child must not change
  return unless $state->is_current;

  logger->log(
    sprintf(
      'Sentry request for %s done: %s',
      $description, $response->description
    ),
    __PACKAGE__
  );

  $state->rate_limits->update($response) unless $response->is_network_error;

  if ($response->is_network_error || $response->is_server_error) {
    my $delay = $state->backoff->failure;
    my $error = $response->description;
    logger->warn(
      defined $delay
      ? "Error: $error, suspending for ${delay}s"
      : "Error: $error",
      __PACKAGE__
    );
    $state->client_reports->record_envelope(
      $response->is_network_error ? NETWORK_ERROR : SEND_ERROR, $envelope);
    return;
  }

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
    $state->client_reports->record_envelope(SEND_ERROR, $envelope);
  }

  # The response body is of no use; parsing it would only expose the
  # process to whatever a server or proxy in between sends
  return;
}

sub flush ($self, $timeout = undef) {
  my $flushed = $self->_loop_sender->flush($timeout);
  return $self->_sender->flush($timeout) && $flushed;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Http - Sends envelopes to Sentry via HTTP

=head1 DESCRIPTION

The default L<Sentry::Transport>. It posts envelopes to the envelope
endpoint of the DSN's Sentry, honors rate limits and suspends sending while
Sentry fails. It sends with L<HTTP::Tiny> and waits for the response,
except inside a running L<Mojo::IOLoop> of an application using
Mojolicious: there it sends in the background with L<Mojo::UserAgent> (see
L<Sentry::SDK/"flush">). Certificates are always verified, redirects are
not followed.

=head1 METHODS

=head2 new

  my $transport = Sentry::Transport::Http->new(dsn => $dsn);

C<dsn> is a L<Sentry::DSN>; C<http_proxy>, C<https_proxy> and C<ca_certs>
are optional, see L<Sentry::SDK/"init">. Dies on unknown attributes.

=head2 from_options

Creates the transport for the options of the client.

=head2 send_envelope, send_envelopes

Sends envelopes, see L<Sentry::Transport>.

=head2 client_reports

The client reports of all transports of the process sending to the same
Sentry.

=head2 flush

Waits for envelopes sent in the background, see L<Sentry::SDK/"flush">.

=cut
