package Sentry::Internal::Transport::Delivery::HttpTiny;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Delivery';

use Sentry::Internal::Type qw(CODE instance_of POSITIVE_NUMBER);
# The release of perl 5.30 has every option used here. Releases before
# 0.083 do not verify certificates by default (CVE-2023-31486), which does
# not matter: verify_SSL is always passed.
use HTTP::Tiny 0.076                      ();
use Sentry::Internal::Clock               ();
use Sentry::Internal::HttpTiny            qw(is_internal_error);
use Sentry::Internal::Logger              qw(logger);
use Sentry::Internal::Process             ();
use Sentry::Internal::Transport::Response ();
use Sentry::Internal::Transport::Retry    ();
use Sentry::Internal::Transport::Timeout  ();
use Sentry::Internal::SdkIo               qw(as_sdk_io);
use Sentry::Internal::Try                 qw(try_catch);
use Time::HiRes                           ();

# Posts requests (Sentry::Internal::Transport::Request) right away and waits for the
# response: works in every process, forked children and event loops included.
# The application waits as well, but in the sender process (waited off).

has connection =>
  (isa => instance_of('Sentry::Internal::Transport::Connection'));

# Seconds a request may take as a whole (option http_timeout)
has timeout => (required => 1, isa => POSITIVE_NUMBER);

# Called with the seconds to pause between attempts instead of sleeping,
# e.g. by the sender process to read from its worker meanwhile. Returns a
# Sentry::Internal::Deadline the request is to be done by, or undef.
has on_pause => (isa => CODE);

# Per process: closing the connection a forked child inherited would shut
# down the TLS session of the parent. Dropping the client leaves that to
# IO::Socket::SSL's destructor, which does not.
has _owner => (is => 'rw');

# Seconds a kept connection may stay unused, like the inactivity_timeout of
# the Mojo delivery. Sentry closes idle connections itself, after which the
# socket waits half-closed for the next request.
has idle_timeout => (is => 'rw', default => 30);
has _used_at     => (is => 'rw');                  # monotonic

use constant _MAX_KEPT_BODY => 64 * 1024;

has _http => (
  is      => 'lazy',
  default => sub ($self) {
    my $connection = $self->connection;
    my $proxy      = $connection->proxy;
    return HTTP::Tiny->new(
      keep_alive => 1,

      # A redirect would take the credentials and the event elsewhere
      max_redirect => 0,

      # HTTP::Tiny keeps the bodies of other than 2xx responses whatever the
      # data callback (see send); one bigger than Sentry's ever are fails
      max_size    => _MAX_KEPT_BODY,
      verify_SSL  => 1,
      SSL_options => $connection->ssl_options,

      # The connection decided; HTTP::Tiny must not read the environment
      proxy       => undef,
      http_proxy  => $proxy,
      https_proxy => $proxy,
      no_proxy    => [],
    );
  }
);

sub _client ($self) {
  if (!Sentry::Internal::Process->owns($self->_owner)) {
    delete $self->@{qw(_http _used_at)};
    $self->_owner(Sentry::Internal::Process->id);
  }
  return $self->_http;
}

# The next request opens a new connection
sub disconnect ($self) {
  delete $self->@{qw(_http _used_at)};
  return;
}

# When (monotonic) the kept connection is due to be closed, if one is kept
sub closes_at ($self) {
  return undef if !$self->{_http} || !defined $self->_used_at;
  return $self->_used_at + $self->idle_timeout;
}

sub close_idle ($self) {
  my $closes_at = $self->closes_at;
  $self->disconnect
    if defined $closes_at && $closes_at <= Sentry::Internal::Clock::monotonic();
  return;
}

# Takes every request. One failing without response may be sent again
# (Sentry::Internal::Transport::Retry): where the application waits, all
# attempts within the time the first one alone may take.
sub send ($self, $request) {
  my $response = $self->_post($request);
  while (defined(my $pause = $request->retry_pause($response, $self->waited))) {
    logger->log(
      sprintf(
        'Sending %s failed: %s, retrying in %.1fs',
        $request->description, $response->description, $pause
      ),
      __PACKAGE__
    );
    my ($paused, $until) = try_catch(
      sub { (!!1, scalar $self->pause_before_retry($pause)) },
      sub ($error) {
        logger->error("Pausing before a retry failed: $error", __PACKAGE__);
        return !!0;
      }
    );
    last if !$paused;
    $request->shorten_to($until);
    last if $request->is_cut_short || !$request->may_retry;
    $response = $self->_post($request);
  }
  $request->respond($response);
  return !!1;
}

sub _post ($self, $request) {
  $self->close_idle;
  my $client = $self->_client;
  $client->timeout(Sentry::Internal::Transport::Timeout->new(
    deadline => $request->attempt_deadline($self->timeout, $self->waited)
  ));
  my $response = as_sdk_io(sub {
    $client->post(
      $request->url,
      {
        headers => $request->headers,
        content => $request->body,

        # Only status and headers count. The body is dropped: kept, the
        # endpoint could fill the memory until the deadline.
        data_callback => sub { },
      }
    );
  });
  $self->_used_at(Sentry::Internal::Clock::monotonic());
  return _response($response);
}

# Returns a Sentry::Internal::Deadline the request is to be done by, if
# on_pause learned one
sub pause_before_retry ($self, $seconds) {
  my $on_pause = $self->on_pause;
  return $on_pause->($seconds) if $on_pause;
  Time::HiRes::sleep($seconds);
  return undef;
}

# The errors of HTTP::Tiny that may be gone a moment later: connecting (see
# Sentry::Internal::Transport::Retry), the connection reset or closed without
# response, the timeout. Not those the SDK causes itself (max_size, a
# missing IO::Socket::SSL) nor TLS failures, which would happen again.
use constant _TRANSIENT_ERROR => qr{
  \A(?:
    Socket\ closed\ by\ remote\ server|
    Could\ not\ (?:read\ from|write\ to)\ (?:SSL\ )?socket|
    Unexpected\ end\ of\ stream|
    Timed\ out\ while\ waiting\ for\ socket
  )
}x;

# The errors HTTP::Tiny reports for what the SDK or HTTP::Tiny itself got
# wrong or lacks. Those of the configuration (URL, proxy, TLS modules,
# certificates) fail every envelope alike; the others (headers, the body,
# the limit of what it keeps, max_size) one envelope.
use constant _MISCONFIGURED => qr{
  \A(?:
    Unsupported\ URL\ scheme|
    Cannot\ parse\ URL|
    \S+\ URL\ must\ be\ in\ format|
    No\ https?_proxy\ defined|
    Can't\ proxy\ https\ over\ https|
    \S+\ [\d.]+\ must\ be\ installed\ for\ https\ support|
    SSL_ca_file\ .*\ not\ found\ or\ not\ readable|
    Couldn't\ find\ a\ CA\ bundle
  )
}x;
use constant _ENVELOPE_ERROR => qr{
  \A(?:
    The\ 'Host'\ header\ must\ not\ be\ provided|
    Invalid\ HTTP\ header\ field|
    Wide\ character|
    Size\ of\ response\ body\ exceeds
  )
}x;

sub _is_transient ($error) {
  my ($connecting) = $error =~ /\ACould not connect to '[^']*': (.*?)\n?\z/s;
  return Sentry::Internal::Transport::Retry->is_socket_error($connecting)
    if defined $connecting;
  return !!($error =~ _TRANSIENT_ERROR);
}

sub _response ($response) {
  if (is_internal_error($response)) {
    my $error = $response->{content};
    return Sentry::Internal::Transport::Response->new(
      error         => $error,
      sdk_error     => !!1,
      misconfigured => !!1
    ) if $error =~ _MISCONFIGURED;
    return Sentry::Internal::Transport::Response->new(
      error     => $error,
      sdk_error => !!1
    ) if $error =~ _ENVELOPE_ERROR;
    return Sentry::Internal::Transport::Response->new(
      error     => $error,
      transient => _is_transient($error),
    );
  }

  my $headers = $response->{headers};
  return Sentry::Internal::Transport::Response->new(
    status      => $response->{status},
    rate_limits => _header(
      $headers, Sentry::Internal::Transport::Response::RATE_LIMITS_HEADER
    ),
    retry_after => _header(
      $headers, Sentry::Internal::Transport::Response::RETRY_AFTER_HEADER
    ),
  );
}

# HTTP::Tiny has the names in lower case, repeated headers as array ref
sub _header ($headers, $name) {
  my $value = $headers->{ lc $name };
  return ref $value ? join(',', $value->@*) : $value;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Delivery::HttpTiny - Internal: posts envelopes with HTTP::Tiny

=head1 DESCRIPTION

Internal L<Sentry::Internal::Transport::Delivery> of L<Sentry::Transport::Http> and
of the sender process (L<Sentry::Internal::Transport::SenderProcess>). Sends each request right
away and waits for the response, at most C<timeout> seconds for the request
as a whole (connect, TLS handshake, sending, response), through the proxy
and with the certificates of its L<Sentry::Internal::Transport::Connection>. A
request failing without response for a transient reason is sent again
once its L<Sentry::Internal::Transport::Retry> paused: by sleeping, or by
C<on_pause>, which the sender process reads its worker with meanwhile.
Certificates are always verified; redirects are not followed.

C<pause_before_retry($seconds)> is the pause before a retry: it returns the
L<Sentry::Internal::Deadline> C<on_pause> learned, if any.

=cut
