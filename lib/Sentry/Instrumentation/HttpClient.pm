package Sentry::Instrumentation::HttpClient;
use Sentry::Internal::Base 'Sentry::Instrumentation';

use Sentry::Instrumentation::HttpClient::Request ();
use Sentry::Scope                                ();
use Sentry::Internal::Tracing::Baggage           qw(with_sentry_entries);

# Its frames sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# What a client library sending its requests over HTTP (e.g. GraphQL::Client)
# knows about the request it is sending, for the HTTP client integration
# recording it (see with_request_details)
our $Request_details;    ## no critic (Variables::ProhibitPackageVars)

sub with_request_details ($class, $details, $code) {
  local $Request_details = $details;    ## no critic (Variables::ProhibitLocalVars)
  return $code->();
}

# An outgoing request as recorded: its URL without credentials, the query
# apart and scrubbed, with the details of with_request_details
sub request ($self, $method, $url) {
  my $details = $Request_details // {};
  my ($bare_url, $query)
    = $self->scrubber(($details->{sensitive_query_parameters} // [])->@*)
    ->url_and_query($url);
  return Sentry::Instrumentation::HttpClient::Request->new(
    method => $method,
    url    => $bare_url,
    query  => $query,
    data   => $details->{data} // {},
    defined $details->{operation} ? (operation => $details->{operation}) : (),
  );
}

# Adds the trace headers for $url to an outgoing request: $header->($name)
# returns a header, $header->($name, $value) sets it, like the header
# methods of HTTP::Headers and Mojo::Headers. $span is the span of the
# request, if any.
sub propagate_trace ($self, $span, $url, $header) {
  Sentry::Instrumentation::guarded(sub {
    return if !Sentry::Scope->get_client->should_propagate_trace($url);

    my ($trace_parent, $sampling_context)
      = Sentry::Scope->trace_propagation($span);
    $header->('sentry-trace' => $trace_parent);
    $header->(baggage =>
        with_sentry_entries(scalar $header->('baggage'), $sampling_context));
  });
  return;
}

# The response to $request (a Sentry::Instrumentation::HttpClient::Request):
# the HTTP status and body size of its span, if any, and the breadcrumb.
# %response: status (none without response: the integration sets the span's
# status), body_size (the Content-Length) and data (more for the breadcrumb)
sub record_response ($self, $span, $request, %response) {
  my ($status, $body_size) = @response{qw(status body_size)};
  if ($span && $status) {
    $span->set_http_status($status);

    # As the JavaScript SDK records it
    $span->set_attribute('http.response.body.size' => 0+ $body_size)
      if defined $body_size && $body_size =~ /\A[0-9]+\z/;
  }

  $self->add_breadcrumb({
    type     => 'http',
    category => 'http',
    data     => {
      $request->breadcrumb_data->%*,
      $status ? ('http.response.status_code' => 0+ $status) : (),
      ($response{data} // {})->%*,
    },
  });
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::HttpClient - What HTTP client integrations record

=head1 SYNOPSIS

  sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

  my $http    = $integration->instrumentation;
  my $request = $http->request($method, $url);
  $http->in_span(
    $request->span_context,
    sub ($span) {
      $http->propagate_trace($span, $url, sub (@args) { $req->header(@args) });
      return $orig->(...);
    },
    sub ($span, $error, $response = undef) {
      $http->record_response(
        $span, $request,
        status    => $response && $response->code,
        body_size => $response && $response->header('Content-Length'),
      );
    }
  );

=head1 DESCRIPTION

The
building block of the integrations of HTTP clients, a
L<Sentry::Instrumentation>: span (op C<http.client>), breadcrumb (type and
category C<http>) and trace headers of an outgoing request.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 request

  my $request = $http->request($method, $url);

The request as recorded, a L<Sentry::Instrumentation::HttpClient::Request>:
its URL without user info, query and fragment, the query apart, its
sensitive parameters filtered, and the details of
L</with_request_details>.

=head2 propagate_trace

  $http->propagate_trace($span, $url, sub { $request->header(@_) });

Adds the C<sentry-trace> and C<baggage> headers to an outgoing request if
C<$url> matches L<Sentry::SDK/"trace_propagation_targets">. The callback
returns the value of the header named by its first argument, or sets it to
the second argument, like the C<header> methods of L<HTTP::Headers> and
L<Mojo::Headers>. Entries of other vendors in an existing C<baggage> header
are kept. C<$span> is the span of the request, if any; without one, the
headers continue the active span or the trace of the isolation scope (see
L<Sentry::SDK/"get_traceparent, get_baggage">).

=head2 record_response

  $http->record_response(
    $span, $request,
    status    => $status,
    body_size => $content_length,
    data      => \%more_breadcrumb_data,
  );

Records the response: the span (if any) gets the HTTP status and
C<http.response.body.size>, if the C<Content-Length> is a number of bytes;
the breadcrumb gets the status as C<http.response.status_code>, and the
further C<data>. Without C<status> (the request failed without response),
the breadcrumb has none and the span's status is left to the integration.

=head2 with_request_details

  my $result = Sentry::Instrumentation::HttpClient->with_request_details(
    {
      operation                  => 'query GetUser',
      data                       => { 'graphql.operation.name' => 'GetUser' },
      sensitive_query_parameters => ['variables'],
    },
    sub { $client->send_over_http(...) }
  );

For integrations of libraries that send their requests through an HTTP
client (e.g. L<Sentry::Integration::GraphQLClient>): calls the code in the
caller's context, and the HTTP client integrations add the details to the
spans and breadcrumbs of the requests it starts (see L</request>). The
values of the C<sensitive_query_parameters> in their URLs are filtered.
The details apply to the requests started while the code runs: also to
those that callbacks of an event loop it runs (e.g. a blocking
Mojo::UserAgent request) start, not to those started by callbacks after it
returned.

=cut
