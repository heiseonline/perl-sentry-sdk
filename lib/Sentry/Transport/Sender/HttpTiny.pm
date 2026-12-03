package Sentry::Transport::Sender::HttpTiny;
use Sentry::Base -base;

# The release of perl 5.30 has every option used here. Releases before
# 0.083 do not verify certificates by default (CVE-2023-31486), which does
# not matter: verify_SSL is always passed.
use HTTP::Tiny 0.076            ();
use List::Util                  qw(min);
use Sentry::Transport::Deadline ();
use Sentry::Transport::Response ();
use Sentry::Util                qw(as_sdk_io);
use Time::HiRes;

# Posts requests (Sentry::Transport::Request) right away and waits for the
# response: works in every process, forked children and event loops included

has connection => undef;    # Sentry::Transport::Connection

# Seconds a request may take as a whole (option http_timeout)
has timeout => 2;

# Per process: closing the connection a forked child inherited would shut
# down the TLS session of the parent. Dropping the client leaves that to
# IO::Socket::SSL's destructor, which does not.
has _pid => undef;

use constant _MAX_KEPT_BODY => 64 * 1024;

has _http => sub ($self) {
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
};

sub _client ($self) {
  if (($self->_pid // 0) != $$) {
    delete $self->{_http};
    $self->_pid($$);
  }
  return $self->_http;
}

# The next request opens a new connection
sub disconnect ($self) {
  delete $self->{_http};
  return;
}

# Returns the requests that were rejected: none, all are sent
sub send ($self, @requests) {
  for my $request (@requests) {
    my $client = $self->_client;
    $client->timeout(Sentry::Transport::Deadline->new(
      at => min(Time::HiRes::time + $self->timeout, $request->deadline // ())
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
    $request->respond(_response($response));
  }
  return;
}

# HTTP::Tiny reports failures without response (connection, TLS, timeout)
# like this, with the error as content
use constant {
  _INTERNAL_ERROR_STATUS => 599,
  _INTERNAL_ERROR_REASON => 'Internal Exception',
};

sub _response ($response) {
  return Sentry::Transport::Response->new(error => $response->{content})
    if $response->{status} == _INTERNAL_ERROR_STATUS
    && $response->{reason} eq _INTERNAL_ERROR_REASON;

  my $headers = $response->{headers};
  return Sentry::Transport::Response->new(
    status      => $response->{status},
    rate_limits => _header($headers, 'x-sentry-rate-limits'),
    retry_after => _header($headers, 'retry-after'),
  );
}

# Repeated headers come as array ref
sub _header ($headers, $name) {
  my $value = $headers->{$name};
  return ref $value ? join(',', $value->@*) : $value;
}

sub flush ($self, $timeout = undef) {
  return 1;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Sender::HttpTiny - Internal: posts envelopes with HTTP::Tiny

=head1 DESCRIPTION

Internal sender of L<Sentry::Transport::Http>. Sends each request right
away and waits for the response, at most C<timeout> seconds for the request
as a whole (connect, TLS handshake, sending, response), through the proxy
and with the certificates of its L<Sentry::Transport::Connection>.
Certificates are always verified; redirects are not followed.

=cut
