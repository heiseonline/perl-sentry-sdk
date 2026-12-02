package Sentry::Integration::Base;
use Mojo::Base -base, -signatures;

use Sentry::Integration::Patcher ();
use Sentry::Logger 'logger';
use Try::Tiny;

has breadcrumbs => 1;
has tracing     => 1;

has _get_current_hub => sub {
  sub { Sentry::Hub->get_current_hub }
};

sub name ($self) { ref $self || $self }

# Integrations patch process-wide code once. Whether and how a patched call
# is recorded is decided per call by the integration instance of the current
# client (see `patch`), so later inits with other options take effect.
sub setup_once ($self, $add_global_event_processor, $get_current_hub) {
  $self->_get_current_hub($get_current_hub);
  $self->install;
  return;
}

sub install ($self) {
  die ref($self) . ' must implement install() or setup_once()';
}

# Wraps $package::$method as soon as $module is loaded. The wrapper is only
# called while the current client has this integration enabled:
#   $wrapper->($integration, $hub, $orig, @args)
sub patch ($self, $module, $package, $method, $wrapper) {
  my $class           = ref $self;
  my $get_current_hub = $self->_get_current_hub;

  Sentry::Integration::Patcher::when_loaded(
    $module => sub {
      Sentry::Integration::Patcher::around(
        $package, $method,
        sub ($orig, @args) {
          my $hub         = $get_current_hub->();
          my $integration = $hub && $hub->client
            && $hub->client->get_integration($class);

          return $orig->(@args) unless $integration;
          return $wrapper->($integration, $hub, $orig, @args);
        }
      );
    }
  );

  return;
}

# Calls $code in the caller's context, inside a child span of the current
# span if tracing is enabled. The span is finished in any case, with status
# internal_error if $code dies; the exception is rethrown unchanged.
# $on_finish->($span, $error, @result) records breadcrumbs and response data.
# Failures of the SDK are logged and never reach the application.
sub in_span ($self, $hub, $span_context, $code, $on_finish = undef) {
  my $want = wantarray;

  my $span = guarded(sub {
    return unless $self->tracing;
    my $parent = $hub->get_current_scope->get_span or return;
    return $parent->start_child($span_context);
  });

  my @result;
  my $ok = eval {
    if    ($want)         { @result    = $code->($span) }
    elsif (defined $want) { $result[0] = $code->($span) }
    else                  { $code->($span) }
    1;
  };
  my $error = $ok ? undef : $@;

  guarded(sub { $on_finish->($span, $error, @result) }) if $on_finish;
  guarded(sub {
    $span->status('internal_error') if defined $error && !$span->status;
    $span->finish;
  })
    if $span;

  die $error unless $ok;
  return $want ? @result : $result[0];
}

# Adds the trace headers for $url to an outgoing request via $set_headers
sub propagate_trace ($self, $hub, $span, $url, $set_headers) {
  return unless $span;
  guarded(sub {
    $set_headers->('sentry-trace' => $span->to_trace_parent)
      if $hub->should_propagate_trace($url);
  });
  return;
}

# Runs SDK code on behalf of the application: an error is logged, not thrown
sub guarded ($code) {
  return try {
    $code->();
  } catch {
    logger->error("Integration failed: $_");
    undef;
  };
}

1;
