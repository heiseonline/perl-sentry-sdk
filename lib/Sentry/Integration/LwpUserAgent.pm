package Sentry::Integration::LwpUserAgent;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

use Mojo::Util qw(dumper);
use Sentry::DataScrubber;
use Sentry::Util 'around';

has _package_name => 'LWP::UserAgent';
has breadcrumbs   => 1;
has tracing       => 1;

sub setup_once ($self, $add_global_event_processor, $get_current_hub) {
  return if (!$self->breadcrumbs && !$self->tracing);

  around(
    $self->_package_name,
    request => sub ($orig, $lwp, $request, @args) {

      # Query strings and userinfo may carry credentials
      my $url = Sentry::DataScrubber->new->url($request->uri->as_string);

      # Exclude Requests to the Sentry server
      return $orig->($lwp, $request, @args)
        if $request->header('x-sentry-auth');

      my $hub = $get_current_hub->();
      my $span;

      if ($self->tracing && (my $parent_span = $hub->get_scope()->get_span)) {
        $span = $parent_span->start_child({
          op          => 'http',
          description => $request->method . ' ' . $url,
          data        => { url => $url, method => $request->method },
        });

        $request->header('sentry-trace' => $span->to_trace_parent)
          if $hub->should_propagate_trace($request->uri->as_string);
      }

      my $result = $orig->($lwp, $request, @args);

      $hub->add_breadcrumb({
        type     => 'http',
        category => 'LWP::UserAgent',
        data     => {
          url         => $url,
          method      => $request->method,
          status_code => $result->code,
        }
      })
        if $self->breadcrumbs;

      if ($span) {
        if ($result->code) {
          $span->set_http_status($result->code);
        }
        $span->finish();
      }

      return $result;
    }
  );
}

1;
