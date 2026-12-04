package Sentry::Integration::LwpUserAgent;
use Sentry::Base 'Sentry::Integration::Base';

sub origin ($self) {'auto.http.lwp_useragent'}

# simple_request sends exactly one HTTP request; request() calls it for
# every redirect and authentication round trip
sub install ($self) {
  $self->patch(
    'LWP::UserAgent',
    'LWP::UserAgent',
    'simple_request',
    sub ($integration, $orig, $ua, $request, @args) {

      # Requests to the Sentry server itself
      return $orig->($ua, $request, @args)
        if $request->header('x-sentry-auth');

      my $method = $request->method;
      my $data
        = $integration->http_request_data($method, $request->uri->as_string);

      return $integration->in_span(
        {
          op          => 'http.client',
          description => "$method $data->{url}",
          data        => $data,
        },
        sub ($span) {
          $integration->propagate_trace(
            $span,
            $request->uri->as_string,
            sub (@args) { $request->header(@args) }
          );
          return $orig->($ua, $request, @args);
        },
        sub ($span, $error, $response = undef) {
          my $status = $response && $response->code;
          if ($span && $status) {
            $span->set_http_status($status);
            $integration->set_response_length($span,
              scalar $response->header('Content-Length'));
          }

          $integration->add_breadcrumb({
            type     => 'http',
            category => 'http',
            data     => {
              %$data,
              $status ? ('http.response.status_code' => 0+ $status) : (),
            },
          })
            if $integration->breadcrumbs;
        }
      );
    }
  );

  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::LwpUserAgent - Spans and breadcrumbs for LWP::UserAgent

=head1 DESCRIPTION

Enabled by default. Records every HTTP request sent by L<LWP::UserAgent>
(and modules built on it, like L<LWP::Simple> and L<WWW::Mechanize>) as span
(op C<http.client>) and breadcrumb (category C<http>), each request of a
redirect chain separately. Credentials in URLs are filtered. Adds the
C<sentry-trace> and C<baggage> headers, see
L<Sentry::SDK/"trace_propagation_targets">.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.lwp_useragent> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
