package Sentry::Integration::LwpUserAgent;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Internal::SpanStatus ();

sub origin ($self) {'auto.http.lwp_useragent'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

# LWP::UserAgent's response to a request that failed without one
# (connection, TLS, timeout: a 500; an unsupported scheme: 501), marked by
# a header
use constant {
  _INTERNAL_HEADER => 'Client-Warning',
  _INTERNAL_VALUE  => 'Internal response',
};

# simple_request sends exactly one HTTP request; request() calls it for
# every redirect and authentication round trip
sub install ($self) {
  $self->patch(
    'LWP::UserAgent',
    'LWP::UserAgent',
    'simple_request',
    {
      before    => \&_start,
      arguments => \&_with_trace_headers,
      after     => \&_record,
      finally   => sub ($integration, $context, $state, $outcome) {
        $state->{http}->end_span($state->{span}, $outcome);
      },
    }
  );

  return;
}

sub _start ($integration, $context, $ua, $request, @) {
  my $http = $integration->instrumentation($context);
  return
    if $http->is_to_sentry($request->uri,
      sub ($name) { $request->header($name) });

  # One the SDK does not record (e.g. without method) is left to LWP
  my $recorded = $http->request($request->method, $request->uri->as_string)
    or return;
  return {
    http     => $http,
    request  => $request,
    recorded => $recorded,
    span     => $http->start_span(sub { $recorded->span_context }),
  };
}

# The request goes as given, with the trace headers
sub _with_trace_headers ($integration, $context, $state, @args) {
  my $request = $state->{request};
  $state->{http}->propagate_trace(
    $state->{span},
    $request->uri->as_string,
    sub (@header) { $request->header(@header) }
  );
  return @args;
}

sub _record ($integration, $context, $state, $outcome) {
  my ($http, $span, $request) = $state->@{qw(http span request)};
  my $response = $outcome->value;
  my $status = $response && !_is_internal($response) ? $response->code : undef;
  $span->set_status(Sentry::Internal::SpanStatus::ERROR) if $span && !$status;
  $http->record_response(
    $span,
    $state->{recorded},
    status    => $status,
    body_size => $status && scalar $response->header('Content-Length'),
    for_event => sub {
      return (
        request_headers  => _headers($request->headers),
        response_headers => _headers($response->headers),
        hint             => { request => $request, response => $response },
      );
    },
  );
  return;
}

sub _is_internal ($response) {
  return ($response->header(_INTERNAL_HEADER) // '') eq _INTERNAL_VALUE;
}

# Repeated headers as list
sub _headers ($headers) {
  return { map { ($_ => _value($headers->header($_))) }
      $headers->header_field_names };
}

sub _value (@values) {
  return @values > 1 ? \@values : $values[0];
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::LwpUserAgent - Spans and breadcrumbs for LWP::UserAgent

=head1 DESCRIPTION

Enabled by default. Records every HTTP request sent by L<LWP::UserAgent>
(and modules built on it, like L<LWP::Simple> and L<WWW::Mechanize>) as span
(op C<http.client>) and breadcrumb (category C<http>), each request of a
redirect chain separately, see L<Sentry::SDK/"Outgoing HTTP requests">.
A request that fails without response (connection, TLS, timeout, an
unsupported scheme: LWP::UserAgent then makes up a response itself, with
the header C<Client-Warning: Internal response>) gets the span status
C<error> and no status code, and is not a failed request (see
L<Sentry::SDK/"capture_failed_requests">).
Adds the C<sentry-trace> and C<baggage> headers, see
L<Sentry::SDK/"trace_propagation_targets">.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.lwp_useragent> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
