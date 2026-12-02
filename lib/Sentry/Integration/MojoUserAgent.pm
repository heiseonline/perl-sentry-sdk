package Sentry::Integration::MojoUserAgent;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

use Sentry::DataScrubber;

sub install ($self) {
  $self->patch(
    'Mojo::UserAgent', 'Mojo::UserAgent', 'start',
    sub ($integration, $hub, $orig, $ua, $tx, $cb = undef) {

      # Requests to the Sentry server itself
      return $orig->($ua, $tx, $cb)
        if $tx->req->headers->header('x-sentry-auth');

      my $on_response
        = Sentry::Integration::Base::guarded(sub { $integration->_start($hub, $tx) })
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

# Starts the span and returns the code recording the response
sub _start ($self, $hub, $tx) {

  # Callbacks of non-blocking requests run after the caller's scope has
  # been popped, so hold on to it instead of asking the hub again later
  my $scope  = $hub->get_current_scope;
  my $method = $tx->req->method;

  # Query strings and userinfo may carry credentials
  my $url = Sentry::DataScrubber->new->url($tx->req->url->to_string);

  my $parent = $self->tracing && $scope->get_span;
  my $span   = $parent && $parent->start_child({
    op          => 'http.client',
    description => "$method $url",
    data        => { url => $url, 'http.request.method' => $method },
  });

  $self->propagate_trace($hub, $span, $tx->req->url->to_abs->to_string,
    sub (%headers) { $tx->req->headers->header(%headers) });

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
    if    ($status)              { $span->set_http_status($status) }
    elsif ($tx->error)           { $span->status('internal_error') }
    $span->finish;
  };
}

1;
