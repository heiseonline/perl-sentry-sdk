package CGI::Application::Plugin::Sentry::Request;
use Mojo::Base -base, -signatures;

use HTTP::Status qw(HTTP_INTERNAL_SERVER_ERROR);
use Scalar::Util qw(weaken);
use Sentry::Hub;
use Sentry::Logger qw(logger);
use Sentry::SDK;
use Sentry::Tracing::Status;
use Try::Tiny qw(catch finally try);

has 'depth';
has failed   => 0;
has finished => 0;
has 'request_data';    # code returning the request data, collected once
has 'transaction';

# The scope stays current until finish(), as CGI::Application offers hooks
# only, no way to wrap the request
sub start ($class, %args) {
  my $hub  = Sentry::Hub->get_current_hub;
  my $self = $class->new(
    depth        => scalar $hub->scopes->@*,
    request_data => $args{request_data},
  );

  # Persistent processes serve many requests, each is a trace of its own
  $hub->push_scope->set_new_propagation_context;
  my $transaction = Sentry::SDK->start_transaction({
    name => $args{name}, op => 'http.server' });
  $self->transaction($transaction);

  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->add_event_processor(_app_hint_processor($args{app}));
    $scope->add_event_processor(_request_processor($args{request_data}));
    $scope->set_tags({ runmode => $args{runmode} });
    $scope->set_transaction_name($args{name});
    $scope->set_span($transaction);
  });

  return $self;
}

# Weak references: the application holds the request, and its destruction
# ends it, also if before_send keeps the hint. Not created in the
# configure_scope callback of start(): a nested closure keeps its enclosing
# closure alive, and with it %args and the application.
sub _app_hint_processor ($app) {
  weaken($app);
  return sub ($event, $hint) {
    weaken($hint->{cgiapp} = $app) if $app && !$hint->{cgiapp};
    return $event;
  };
}

sub _request_processor ($request_data) {
  return sub ($event, $hint) {
    $event->{request} //= { $request_data->()->%* };
    return $event;
  };
}

# An error_mode that answers with a status of its own below 500 (e.g. 404 for
# a "not found" exception) handled the error; otherwise the request failed
sub finish ($self, $http_status = undef, $status_set_by_application = 0) {
  return if $self->finished;
  $self->finished(1);

  # A scope left on the stack would leak into all later requests of a
  # persistent process
  try {
    my $transaction = $self->transaction or return;

    # Only sampled transactions are sent, only they need the request data
    $transaction->request($self->request_data->()) if $transaction->sampled;
    $transaction->set_http_status($http_status)    if $http_status;
    $transaction->status(Sentry::Tracing::Status->InternalError)
      if $self->failed
      && !($status_set_by_application
        && $http_status < HTTP_INTERNAL_SERVER_ERROR);
    $transaction->finish;
  } finally {
    # Also drops scopes the application pushed and did not pop
    my $hub = Sentry::Hub->get_current_hub;
    $hub->pop_scope while $hub->scopes->@* > $self->depth;
  };
}

# Requests that died outside of the run mode (e.g. in cgiapp_prerun or
# error_mode) reach neither the error nor the teardown callback
sub DESTROY ($self) {
  return if ${^GLOBAL_PHASE} eq 'DESTRUCT' || $self->finished;

  # Only shields the caller's error and status variables from finish()
  local ($@, $!, $?);    ## no critic (Variables::RequireInitializationForLocalVars)
  $self->failed(1);

  # A failing SDK must not change what the application does
  try { $self->finish } catch { logger->error("Sentry::SDK failed: $_") };
}

1;
