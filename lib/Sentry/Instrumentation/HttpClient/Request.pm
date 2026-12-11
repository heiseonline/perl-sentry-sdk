package Sentry::Instrumentation::HttpClient::Request;
use Sentry::Internal::Base -base;

has method => sub { die 'method is required' };
has url    => sub { die 'url is required' }; # a Sentry::Internal::URL, scrubbed
has operation       => undef;
has attributes      => sub { {} };
has take_breadcrumb => undef;
has requested_url   => sub { die 'requested_url is required' };
has records_failure => !!1;

# Its response arrives in an event loop, not where it was sent
has asynchronous => !!0;

# Its span names the code that sent it, if slow (enable_http_request_source)
has records_source => !!0;

# The frames of the code sending it (see Sentry::Internal::Stacktrace->frames_from_caller),
# with enable_http_request_source and of asynchronous requests
has caller_frames => undef;

# https://develop.sentry.dev/sdk/telemetry/traces/structuring-data/: the
# URL without query and fragment, as in names of spans and the url of
# breadcrumbs
sub bare_url ($self) {
  return $self->url->clone(query => undef, fragment => undef)->to_string;
}

# The query as http.query holds it: with its "?"
# (https://conventions.sentry.dev/attributes/http/#http-query)
sub http_query ($self) {
  my $query = $self->url->query;
  return defined $query && length $query ? "?$query" : undef;
}

sub server_address ($self) {
  my $host = $self->url->host;
  return undef if !defined $host || !length $host;
  return $host =~ s/\A\[(.*)\]\z/$1/sr;    # an IPv6 address
}

# One server however URLs name it (see Sentry::Internal::URL->origin)
sub server ($self) {
  return $self->url->origin;
}

sub server_port ($self) {
  my $url = $self->url;
  return undef         if !defined $self->server_address;
  return 0+ $url->port if defined $url->port;
  return $url->default_port;
}

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#spec-http-spans:
# named METHOD scheme://host/path, followed by the operation of
# with_request_details in parentheses
# (https://develop.sentry.dev/sdk/foundations/client/integrations/graphql/#spec-graphql-performance-client).
# url.full is the whole URL, scrubbed
# (https://develop.sentry.dev/sdk/foundations/client/data-collection/#urls).
sub span_context ($self) {
  my $operation = $self->operation;
  my ($address, $port) = ($self->server_address, $self->server_port);
  return {
    op          => 'http.client',
    description => join(' ',
      $self->method, $self->bare_url,
      defined $operation ? "($operation)" : ()),
    data => {
      'url.full' => $self->url->to_string,
      defined $address ? ('server.address' => $address) : (),
      defined $port ? ('server.port' => $port) : (), $self->_common_data,
      $self->attributes->%*,
    },
  };
}

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#spec-http-breadcrumbs
sub breadcrumb_data ($self) {
  return { url => $self->bare_url, $self->_common_data };
}

sub _common_data ($self) {
  my $query = $self->http_query;
  return (
    'http.request.method' => $self->method,
    defined $query ? ('http.query' => $query) : (),
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::HttpClient::Request - An outgoing HTTP request as recorded

=head1 DESCRIPTION

Made by
L<Sentry::Instrumentation::HttpClient/"request">, already scrubbed.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 ATTRIBUTES

=head2 method

The HTTP method.

=head2 url

The URL as recorded, a C<Sentry::Internal::URL>: see
L<Sentry::DataScrubber/"outgoing_url">.

=head2 requested_url

The URL as the application requested it, not recorded: matched against
L<Sentry::SDK/"failed_request_targets">, as trace headers go by the URL
requested.

=head2 asynchronous

Whether the response arrives in an event loop rather than where the
request was sent.

=head2 records_source

Whether the span of a slow request names the code that sent it (see
L<Sentry::SDK/"enable_http_request_source">).

=head2 records_failure

Whether a failed response becomes an error event here (see
L<Sentry::SDK/"capture_failed_requests">); not if the library sending the
request records failures itself.

=head2 operation

What the request is about, named in parentheses after the URL (e.g. the
GraphQL operation).

=head2 attributes

Further attributes of the span.

=head2 take_breadcrumb

Code taking the request's breadcrumb instead of adding it, see
L<Sentry::Instrumentation::HttpClient/"with_request_details">.

=head1 METHODS

=head2 server

  my $server = $request->server;    # https://api.example.com

For integrations of the SDK; may change. Scheme, host and port of the URL:
in lower case, without userinfo and without the default port of the scheme.

=head2 bare_url

The URL without query and fragment.

=head2 http_query

The query with its C<?>, undef if there is none.

=head2 server_address, server_port

Host and port of the URL, the port of its scheme (C<http>, C<https>) if
it names none. Undef for a relative URL.

=head2 span_context

The context of the request's span, for
L<Sentry::Instrumentation/"in_span">: op C<http.client>, named after method
and URL without query, with the attributes C<url.full>, C<server.address>,
C<server.port>, C<http.request.method>, C<http.query> and the
L</attributes>.

=head2 breadcrumb_data

The data of the request's breadcrumb: C<url> (without query),
C<http.request.method> and C<http.query>.

=cut
