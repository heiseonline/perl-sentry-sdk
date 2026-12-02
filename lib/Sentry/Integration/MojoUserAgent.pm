package Sentry::Integration::MojoUserAgent;
use Sentry::Base 'Sentry::Integration::Base';

use Sentry::DataScrubber ();
use Sentry::Scope        ();

sub install ($self) {
  $self->patch(
    'Mojo::UserAgent',
    'Mojo::UserAgent',
    'start',
    sub ($integration, $orig, $ua, $tx, $cb = undef) {

      # Requests to the Sentry server itself
      return $orig->($ua, $tx, $cb)
        if $tx->req->headers->header('x-sentry-auth');

      my $on_response
        = Sentry::Integration::Base::guarded(sub { $integration->_start($tx) })
        // sub { };

      # Non-blocking: start() returns right away, the response arrives later.
      # The caller's callback must run even if recording fails, or promises
      # and event loops waiting for it would hang.
      return $orig->(
        $ua, $tx,
        sub ($ua, $tx) {
          Sentry::Integration::Base::guarded(sub { $on_response->($tx) });
          $cb->($ua, $tx);
        }
      ) if $cb;

      my $result = $orig->($ua, $tx);
      Sentry::Integration::Base::guarded(sub { $on_response->($result) });
      return $result;
    }
  );

  return;
}

# What _start uses of the transaction
use constant _USED_API => (
  ['Mojo::Transaction',       qw(req res error)],
  ['Mojo::Message::Request',  qw(method url headers)],
  ['Mojo::Message::Response', qw(code)],
  ['Mojo::URL',               qw(to_abs to_string)],
  ['Mojo::Headers',           qw(header)],
);

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(_USED_API);
}

# Starts the span and returns the code recording the response
sub _start ($self, $tx) {

  # Callbacks of non-blocking requests may run in other scopes, so hold on
  # to those of the request
  my $scope  = Sentry::Scope->get_isolation_scope;
  my $req    = $tx->req;
  my $method = $req->method;

  # Query strings and userinfo may carry credentials
  my $url
    = Sentry::DataScrubber->from_current_client->url($req->url->to_string);

  my $parent = $self->tracing && Sentry::Scope->get_active_span;
  my $span   = $parent        && $parent->start_child({
    op          => 'http.client',
    description => "$method $url",
    data        => { url => $url, 'http.request.method' => $method },
  });

  $self->propagate_trace(
    $span,
    $req->url->to_abs->to_string,
    sub (%headers) { $req->headers->header(%headers) }
  );

  return sub ($tx) {
    my $status = $tx->res->code;

    $scope->add_breadcrumb({
      type     => 'http',
      category => 'http',
      data     => {
        url                         => $url,
        'http.request.method'       => $method,
        'http.response.status_code' => $status,
      },
    })
      if $self->breadcrumbs;

    return unless $span;
    if    ($status)    { $span->set_http_status($status) }
    elsif ($tx->error) { $span->status('internal_error') }
    $span->finish;
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MojoUserAgent - Spans and breadcrumbs for Mojo::UserAgent

=head1 DESCRIPTION

Enabled by default. Records blocking and non-blocking requests of
L<Mojo::UserAgent> as span (op C<http.client>) and breadcrumb (category
C<http>). Non-blocking requests are recorded when the response arrives,
their breadcrumb goes to the isolation scope that was in effect when the
request was started. Credentials in URLs are filtered. Adds the C<sentry-trace> header,
see L<Sentry::SDK/"trace_propagation_targets">.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=cut
