package Sentry::Transport::Sender::HttpTiny;
use Sentry::Base -base;

# 0.083 fixed CVE-2023-31486: before, certificates were not verified by
# default, and perl 5.30 to 5.36 ship older releases
use HTTP::Tiny 0.083            ();
use Sentry::Logger              qw(logger);
use Sentry::Transport::Response ();

# Posts requests (Sentry::Transport::Request) right away and waits for the
# response: works in every process, forked children and event loops included

use constant _TIMEOUT       => 2;
use constant _PROXY_OPTIONS => qw(proxy http_proxy https_proxy);

# Proxies come from http_proxy, https_proxy, all_proxy and no_proxy. One
# HTTP::Tiny rejects must not keep the events from being sent.
has _http => sub {
  my %options = (timeout => _TIMEOUT, verify_SSL => 1, keep_alive => 1);
  return eval { HTTP::Tiny->new(%options) } // do {
    logger->warn("Ignoring the proxy environment: $@", __PACKAGE__);
    HTTP::Tiny->new(%options, map { ($_ => undef) } _PROXY_OPTIONS);
  };
};

# Returns the requests that were rejected: none, all are sent
sub send ($self, @requests) {
  for my $request (@requests) {
    my $response = $self->_http->post($request->url,
      { headers => $request->headers, content => $request->body });
    $request->on_response->(_response($response));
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
away and waits for the response, at most two seconds of inactivity.
Certificates of https DSNs are always verified. Proxies are taken from the
environment (C<http_proxy>, C<https_proxy>, C<all_proxy>, C<no_proxy>).

=cut
