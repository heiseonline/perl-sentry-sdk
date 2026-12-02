package Sentry::Integration::LwpUserAgent;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

use Sentry::DataScrubber;

# simple_request sends exactly one HTTP request; request() calls it for
# every redirect and authentication round trip
sub install ($self) {
  $self->patch(
    'LWP::UserAgent',
    'LWP::UserAgent',
    'simple_request',
    sub ($integration, $hub, $orig, $ua, $request, @args) {

      # Requests to the Sentry server itself
      return $orig->($ua, $request, @args)
        if $request->header('x-sentry-auth');

      # Query strings and userinfo may carry credentials
      my $url = Sentry::DataScrubber->from_current_client->url(
        $request->uri->as_string);
      my $method = $request->method;

      return $integration->in_span(
        $hub,
        {
          op          => 'http.client',
          description => "$method $url",
          data        => { url => $url, 'http.request.method' => $method },
        },
        sub ($span) {
          $integration->propagate_trace(
            $hub, $span,
            $request->uri->as_string,
            sub (%headers) { $request->header(%headers) }
          );
          return $orig->($ua, $request, @args);
        },
        sub ($span, $error, $response = undef) {
          my $status = $response && $response->code;
          $span->set_http_status($status) if $span && $status;

          $hub->add_breadcrumb({
            type     => 'http',
            category => 'http',
            data     => {
              url                         => $url,
              'http.request.method'       => $method,
              'http.response.status_code' => $status,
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
C<sentry-trace> header, see L<Sentry::SDK/"trace_propagation_targets">.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=cut
