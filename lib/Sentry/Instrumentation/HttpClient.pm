package Sentry::Instrumentation::HttpClient;
use Sentry::Internal::Base 'Sentry::Instrumentation';

use List::Util                                          qw(any);
use Sentry::Instrumentation::HttpClient::FailedRequests ();
use Sentry::Instrumentation::HttpClient::Request        ();
use Sentry::Instrumentation::Local                      qw(local_value);
use Sentry::Internal::HttpStatus
  qw(FIRST_CLIENT_ERROR FIRST_SERVER_ERROR FIRST_SUCCESS);
use Sentry::Internal::JSON                qw(true);
use Sentry::Internal::Parameterize        qw(parameterize_key);
use Sentry::Internal::Tracing::SpanStart  ();
use Sentry::Internal::Transport::Protocol ();
use Sentry::Scope                         ();
use Sentry::Severity                      ();
use Sentry::Internal::Stacktrace          ();
use Sentry::Internal::Tracing::PropagationContext
  qw(BAGGAGE_HEADER SENTRY_TRACE_HEADER TRACEPARENT_HEADER);
use Sentry::Internal::Tracing::Baggage qw(with_sentry_entries);

# Its frames sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# What a client library sending its requests over HTTP (e.g. GraphQL::Client)
# knows about the request it is sending, for the HTTP client integration
# recording it (see local_request_details)
our $Request_details;    ## no critic (Variables::ProhibitPackageVars)

sub local_request_details ($class, $details) {
  return local_value(\$Request_details, $details);
}

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/:
# "Every HTTP client integration MUST exclude HTTP requests that match the
# configured DSN": recorded, a request failing there would be sent to the
# same endpoint again. The SDK's own requests carry its auth header, also
# those to the DSN of another client. $headers: a hash (names in any case)
# or code returning a header by name.
sub is_to_sentry ($self, $url, $headers = undef) {
  return !!Sentry::Instrumentation::guarded(sub {
    return !!1 if defined $headers && _has_auth_header($headers);
    return defined $url && $self->context->core->is_sentry_url("$url");
  });
}

sub _has_auth_header ($headers) {
  my $name = Sentry::Internal::Transport::Protocol::AUTH_HEADER;
  return defined $headers->($name) if ref $headers eq 'CODE';
  return any { lc eq lc $name } keys $headers->%*;
}

# An outgoing request as recorded: its URL scrubbed (see
# Sentry::DataScrubber->outgoing_url), with the details of
# local_request_details and the frames of the code sending it where they
# are needed: the response of an asynchronous client arrives in the event
# loop, without them. Taking them costs some microseconds, so only for
# enable_http_request_source (record_response resolves them only for slow
# requests) and for the failure an asynchronous request may become.
# A request without method or URL is the HTTP client's to refuse (LWP
# answers 400): nothing to record
sub request ($self, $method, $url, %how) {
  return undef if !defined $method || !defined $url;
  my $details = $Request_details // {};
  my $records_failure
    = !exists $details->{records_failure} || !!$details->{records_failure};
  my $records_source
    = $self->context->options->enable_http_request_source && _records_spans();
  return Sentry::Instrumentation::HttpClient::Request->new(
    ($how{asynchronous} && $records_failure)
      || $records_source
    ? (caller_frames => Sentry::Internal::Stacktrace->frames_from_caller)
    : (),
    asynchronous    => !!$how{asynchronous},
    records_failure => $records_failure,
    records_source  => !!$records_source,
    method          => $method,
    url => $self->scrubber(($details->{sensitive_query_parameters} // [])->@*)
      ->outgoing_url($url),
    requested_url => "$url",
    attributes    => $details->{attributes} // {},
    defined $details->{operation} ? (operation => $details->{operation}) : (),
    $details->{take_breadcrumb}
    ? (take_breadcrumb => $details->{take_breadcrumb})
    : (),
  );
}

# Adds the trace headers for $url to an outgoing request: $header->($name)
# returns a header, $header->($name, $value) sets it, like the header
# methods of HTTP::Headers and Mojo::Headers. $span is the span of the
# request, if any.
sub propagate_trace ($self, $span, $url, $header) {
  Sentry::Instrumentation::guarded(sub {
    my $context = $self->context;
    return if !$context->core->should_propagate_trace($url);

    my ($trace_parent, $sampling_context)
      = Sentry::Scope->trace_propagation($span, $context->core);
    $header->(SENTRY_TRACE_HEADER, $trace_parent);
    $header->(
      BAGGAGE_HEADER,
      with_sentry_entries(
        scalar $header->(BAGGAGE_HEADER), $sampling_context
      )
    );
    $header->(TRACEPARENT_HEADER, _w3c_traceparent($trace_parent))
      if $context->options->propagate_traceparent;
  });
  return;
}

# https://develop.sentry.dev/sdk/foundations/trace-propagation/#spec-propagate-traceparent:
# version 00, flags 01 if sampled, 00 if not or not decided
sub _w3c_traceparent ($sentry_trace) {
  my ($trace_id, $span_id, $sampled) = split /-/, $sentry_trace;
  return join '-', '00', $trace_id, $span_id,
    ($sampled // '') eq '1' ? '01' : '00';
}

# The response to $request (a Sentry::Instrumentation::HttpClient::Request):
# the HTTP status and body size of its span, if any, the breadcrumb, and
# the error of a failed request (see capture_failed_requests).
# %response: status (none without response: the integration sets the span's
# status), body_size (the Content-Length), data (more for the breadcrumb)
# and for_event, code returning what the error of a failed request gets:
# request_headers, response_headers and the hint (the client's request and
# response objects)
sub record_response ($self, $span, $request, %response) {
  my ($status, $body_size) = @response{qw(status body_size)};
  $body_size
    = defined $body_size && $body_size =~ /\A[0-9]+\z/ ? 0+ $body_size : undef;
  $self->_add_request_source($span, $request) if $span && $span->is_recording;
  if ($span && $status) {
    $span->set_http_status($status);
    $span->set_attribute('http.response.body.size' => $body_size)
      if defined $body_size;
  }

  my $level      = $status && _level($status);
  my $breadcrumb = {
    type     => 'http',
    category => 'http',
    $level ? (level => $level) : (),
    data => {
      $request->breadcrumb_data->%*,
      $status            ? ('http.response.status_code' => 0+ $status) : (),
      defined $body_size ? ('http.response.body.size'   => $body_size) : (),
      ($response{data} // {})->%*,
    },
  };
  if (my $take = $request->take_breadcrumb) {
    $take->($breadcrumb);
  } else {
    $self->add_breadcrumb($breadcrumb);
  }

  # A relative URL is the application's own (e.g. Test::Mojo's requests):
  # its errors are its own events already
  $self->_capture_failed($request, $status, $body_size, $response{for_event})
    if $status
    && $request->records_failure
    && defined $request->server_address
    && Sentry::Instrumentation::HttpClient::FailedRequests->of_options(
      $self->context->options)->captures($status, $request->requested_url);
  return;
}

# Whether a span started now would be recorded: in a trace sampled out
# the frames would be taken for nothing
sub _records_spans () {
  my $active = Sentry::Scope->get_active_span or return !!0;
  return Sentry::Internal::Tracing::SpanStart::standing_parent($active)
    ->is_recording;
}

# https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource:
# only where the response took longer than the threshold
sub _add_request_source ($self, $span, $request) {
  return if !$request->records_source;
  my $frames = $request->caller_frames or return;
  return
    if !$span->took_longer_than(
      $self->context->options->http_request_source_threshold_ms);
  $self->add_code_source($span, $frames);
  return;
}

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#spec-http-breadcrumbs
sub _level ($status) {
  return Sentry::Severity::ERROR   if $status >= FIRST_SERVER_ERROR;
  return Sentry::Severity::WARNING if $status >= FIRST_CLIENT_ERROR;
  return Sentry::Severity::INFO    if $status >= FIRST_SUCCESS;
  return undef;
}

# The trace headers are the SDK's, not the application's: some clients
# hand over the headers as sent, others those the application gave
use constant _TRACE_HEADERS =>
  { map { ($_ => 1) } SENTRY_TRACE_HEADER, BAGGAGE_HEADER, TRACEPARENT_HEADER };

sub _without_trace_headers ($headers) {
  return $headers if !$headers;
  return { map { ($_ => $headers->{$_}) }
    grep { !_TRACE_HEADERS->{ lc $_ } } keys $headers->%* };
}

use constant _EXCEPTION_TYPE => 'HTTPClientError';

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors:
# a synthetic exception with the stack of the call (a snapshot), the
# request and the response context. Unlike the spec, on by default: the
# headers and the values of the query come only with send_default_pii.
sub _capture_failed ($self, $request, $status, $body_size, $for_event) {
  my ($grouped_by, $fingerprint) = _failure($request, $status);
  Sentry::Instrumentation::HttpClient::FailedRequests->capture_once(
    $self->context,
    $fingerprint,
    sub {
      my %details    = $for_event ? $for_event->() : ();
      my $scrubber   = $self->scrubber;
      my $stacktrace = _stacktrace_of($self->context->core, $request);
      $stacktrace->snapshot(!!1) if $stacktrace;
      # Headers name the user (cookies, IPs, user headers of proxies):
      # personal data, as in the request data of web frameworks
      my ($request_headers, $response_headers)
        = $scrubber->send_default_pii
        ? map { $_ && $_->%* ? $scrubber->headers($_) : undef }
        _without_trace_headers($details{request_headers}),
        $details{response_headers}
        : ();
      my $query = $request->url->query;

      Sentry::Scope->get_current_scope->capture_event_by(
        $self->context->client,
        {
          level     => Sentry::Severity::ERROR,
          exception => {
            values => [{
              type => _EXCEPTION_TYPE,
              # The spec's message names no server: issues of different
              # backends would look the same. It gets what the issue groups.
              value =>
                "HTTP Client Error with status code: $status $grouped_by",
              mechanism => { type => $self->origin, handled => true },
              $stacktrace ? (stacktrace => $stacktrace) : (),
            }]
          },
          request => {
            method => $request->method,
            url    => $request->bare_url,
            defined $query && length $query ? (query_string => $query) : (),
            $request_headers ? (headers => $request_headers)           : (),
          },
          contexts => {
            response => {
              type        => 'response',
              status_code => 0+ $status,
              defined $body_size ? (body_size => $body_size)        : (),
              $response_headers  ? (headers   => $response_headers) : (),
            }
          },
          fingerprint => $fingerprint,
        },
        $details{hint} // {}
      );
    }
  );
  return;
}

# Where the request was sent from. The response of an asynchronous one
# arrives in the event loop: its stack would show the loop alone, so none
# rather than that. A blocking one's stack is the sender's, with variables.
sub _stacktrace_of ($core, $request) {
  return $core->current_stacktrace if !$request->asynchronous;
  my $frames = $request->caller_frames or return undef;
  return Sentry::Internal::Stacktrace->new(
    caller_frames => $frames,
    $core->stacktrace_options
  );
}

# The spec leaves grouping open. By the stack, a failing backend would make
# an issue per place calling it and per retry. Server errors and
# throttling are the backend's, the same on each endpoint: by server and
# status, as names in paths (e.g. /articles/news/) are no ids to mask.
# Other statuses are mostly the caller's mistake with an endpoint: by
# method and path, too, as up to 2.1.3. Returns what the message names
# (what the issue groups) and the fingerprint.
sub _failure ($request, $status) {
  my $server = $request->server;
  return ("from $server", [_EXCEPTION_TYPE, $server, "$status"])
    if Sentry::Instrumentation::HttpClient::FailedRequests->is_backend_failure(
      $status);

  my $path   = $request->url->path;
  my $method = uc $request->method;
  $path = parameterize_key(defined $path && length $path ? $path : '/');
  return ("for $method $server$path",
    [_EXCEPTION_TYPE, $method, $server, $path, "$status"]);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::HttpClient - What HTTP client integrations record

=head1 SYNOPSIS

  sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

  # In the phases of Sentry::Integration::Base's patch
  before => sub ($integration, $context, $ua, $req, @) {
    my $http    = $integration->instrumentation($context);
    my $request = $http->request($req->method, $req->uri) or return;
    return { request => $request, span => $http->start_span(sub { $request->span_context }) };
  },
  arguments => sub ($integration, $context, $call, $ua, $req, @rest) {
    $integration->instrumentation($context)->propagate_trace(
      $call->{span}, $req->uri, sub (@args) { $req->header(@args) });
    return ($ua, $req, @rest);
  },
  after => sub ($integration, $context, $call, $outcome) {
    my $response = $outcome->value;
    $integration->instrumentation($context)->record_response(
      $call->{span}, $call->{request},
      status    => $response && $response->code,
      body_size => $response && $response->header('Content-Length'),
    );
  },
  finally => sub ($integration, $context, $call, $outcome) {
    $integration->instrumentation($context)->end_span($call->{span}, $outcome);
  },

=head1 DESCRIPTION

The
building block of the integrations of HTTP clients, a
L<Sentry::Instrumentation>: span (op C<http.client>), breadcrumb (type and
category C<http>) and trace headers of an outgoing request.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 is_to_sentry

  return $orig->(@args) if $http->is_to_sentry($url);
  return $orig->(@args)
    if $http->is_to_sentry($url, sub ($name) { $request->header($name) });
  return $orig->(@args) if $http->is_to_sentry($url, \%headers);

Whether C<$url> is an endpoint of the DSN (see L<Sentry::DSN/"is_endpoint">)
or the headers of the request, if given, have Sentry's auth header
(C<X-Sentry-Auth>), which the SDK's own requests carry, also those to the
DSN of another client. C<$headers> is a hash of the headers, their names
in any case, or code returning a header by its name.
Integrations leave such requests alone, no span, breadcrumb, trace headers
or error event, as the
L<HTTP client spec|https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/>
asks.

=head2 request

  my $request = $http->request($method, $url, %how);

The request as recorded, a L<Sentry::Instrumentation::HttpClient::Request>:
its URL scrubbed (see L<Sentry::DataScrubber/"outgoing_url">), with the
details of L</local_request_details>. C<< asynchronous => 1 >> in C<%how>
tells a request whose response arrives in an event loop: the error event
of a failed one (see L</record_response>) gets the stack of the code that
sent it, as the loop's would not show it.
C<undef> without method or URL: the HTTP client refuses such a request
itself, there is nothing to record.

=head2 propagate_trace

  $http->propagate_trace($span, $url, sub { $request->header(@_) });

Adds the C<sentry-trace> and C<baggage> headers to an outgoing request if
C<$url> matches L<Sentry::SDK/"trace_propagation_targets">, and the W3C
C<traceparent> header with L<Sentry::SDK/"propagate_traceparent">. The
callback returns the value of the header named by its first argument, or
sets it to the second argument, like the C<header> methods of
L<HTTP::Headers> and L<Mojo::Headers>. Entries of other vendors in an
existing C<baggage> header are kept. C<$span> is the span of the request,
if any; without one, the headers continue the active span or the trace of
the isolation scope (see L<Sentry::SDK/"get_traceparent, get_baggage">).

=head2 record_response

  $http->record_response(
    $span, $request,
    status    => $status,
    body_size => $content_length,
    data      => \%more_breadcrumb_data,
    for_event => sub {
      return (
        request_headers  => \%request_headers,
        response_headers => \%response_headers,
        hint             => { request => $req, response => $res },
      );
    },
  );

Records the response: the span (if any) gets the HTTP status and
C<http.response.body.size>, if the C<Content-Length> is a number of bytes;
the breadcrumb gets the status as C<http.response.status_code>, the body
size, the further C<data> and a level by the status (C<info> for 2xx and
3xx, C<warning> for 4xx, C<error> for 5xx). Without C<status> (the request
failed without response), the breadcrumb has neither status nor level and
the span's status is left to the integration.

A response L<Sentry::SDK/"capture_failed_requests"> asks for becomes an
error event; C<for_event> returns what it gets beyond the request as
recorded: the headers of request (without the trace headers
C<sentry-trace>, C<baggage> and C<traceparent>) and response (repeated
ones as lists, sensitive ones filtered), sent only with
L<Sentry::SDK/"send_default_pii">, and the hint (see L<Sentry::SDK/"before_send">).
It is called only then.

=head2 local_request_details

  before => sub ($integration, $context, $client, @args) {
    return Sentry::Instrumentation::HttpClient->local_request_details({
      operation                  => 'query GetUser',
      attributes                 => { 'graphql.operation.name' => 'GetUser' },
      sensitive_query_parameters => ['variables'],
      take_breadcrumb            => sub ($breadcrumb) { ... },
      records_failure            => 0,
    });
  },

For integrations of libraries that send their requests through an HTTP
client (e.g. L<Sentry::Integration::GraphQLClient>): until the returned
object goes (see L<Sentry::Instrumentation::Local>), e.g. with the state of
a phase of L<Sentry::Integration::Base/"patch">, the HTTP client
integrations add the details to the requests started (see L</request>): the
C<operation> to the names of their spans, the C<attributes> to the spans.
The values of the C<sensitive_query_parameters> in their URLs are
filtered. Instead of adding the breadcrumb of a request, they pass it to
C<take_breadcrumb>, which may merge it into one of its own; with a false
C<records_failure>, a failed response becomes no error event (the library
records failures itself). The details apply to the requests started
meanwhile: also to those that callbacks of an event loop the call runs
(e.g. a blocking Mojo::UserAgent request) start, not to those started by
callbacks after it returned.

=cut
