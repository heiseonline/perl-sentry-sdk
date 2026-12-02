package Sentry::Integration::MojoUserAgent;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

use Sentry::DataScrubber;
use Sentry::Util 'around';

has breadcrumbs => 1;
has tracing     => 1;

sub setup_once ($self, $add_global_event_processor, $get_current_hub) {
  return if (!$self->breadcrumbs && !$self->tracing);

  around(
    'Mojo::UserAgent',
    start => sub ($orig, $ua, $tx, $cb = undef) {

      # Exclude Requests to the Sentry server
      return $orig->($ua, $tx, $cb)
        if $tx->req->headers->header('x-sentry-auth');

      # Callbacks of non-blocking requests run after the caller's scope has
      # been popped, so hold on to it instead of asking the hub again later
      my $scope = $get_current_hub->()->get_current_scope;

      # Query strings and userinfo may carry credentials
      my $url = Sentry::DataScrubber->new->url($tx->req->url->to_string);
      my $span;

      if ($self->tracing && (my $parent_span = $scope->get_span)) {
        $span = $parent_span->start_child({
          op          => 'http.client',
          description => $tx->req->method . ' ' . $url,
          data        => { url => $url, method => $tx->req->method },
        });

        $tx->req->headers->add('sentry-trace' => $span->to_trace_parent)
          if $get_current_hub->()
          ->should_propagate_trace($tx->req->url->to_abs->to_string);
      }

      my $on_response = sub ($tx) {
        $scope->add_breadcrumb({
          type     => 'http',
          category => 'Mojo::UserAgent',
          data     => {
            url         => $url,
            method      => $tx->req->method,
            status_code => $tx->res->code,
          },
        })
          if $self->breadcrumbs;

        if ($span) {
          if (my $http_status = $tx->res->code) {
            $span->set_http_status($http_status);
          }
          $span->finish();
        }
      };

      if ($cb) {
        return $orig->(
          $ua, $tx,
          sub ($ua, $tx) {
            $on_response->($tx);
            $cb->($ua, $tx);
          }
        );
      }

      my $result = $orig->($ua, $tx);
      $on_response->($result);
      return $result;
    }
  );
}

1;
