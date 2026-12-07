package Sentry::Integration::LwpUserAgent;
use Sentry::Internal::Base 'Sentry::Integration::Base';

sub origin ($self) {'auto.http.lwp_useragent'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

# simple_request sends exactly one HTTP request; request() calls it for
# every redirect and authentication round trip
sub install ($self) {
  $self->patch(
    'LWP::UserAgent',
    'LWP::UserAgent',
    'simple_request',
    sub ($integration, $orig, $ua, $request, @args) {

      # Requests to Sentry: with its auth header, or to the client's DSN
      my $http = $integration->instrumentation;
      return $orig->($ua, $request, @args)
        if $request->header('x-sentry-auth')
        || $http->is_to_sentry($request->uri);

      my $recorded
        = $http->request($request->method, $request->uri->as_string);
      return $http->in_span(
        sub { $recorded->span_context },
        sub ($span) {
          $http->propagate_trace(
            $span,
            $request->uri->as_string,
            sub (@args) { $request->header(@args) }
          );
          return $orig->($ua, $request, @args);
        },
        sub ($span, $error, $response = undef) {
          $http->record_response(
            $span,
            $recorded,
            status    => $response && $response->code,
            body_size => $response
              && scalar $response->header('Content-Length'),
            for_event => sub {
              return (
                request_headers  => _headers($request->headers),
                response_headers => _headers($response->headers),
                hint => { request => $request, response => $response },
              );
            },
          );
        }
      );
    }
  );

  return;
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
