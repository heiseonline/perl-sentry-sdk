package Sentry::Internal::Tracing::Propagation;
use Sentry::Internal::Base;

use Sentry::Internal::Tracing::Baggage ();
use Sentry::Scope                      ();

# The trace propagation API of Sentry::SDK
# (https://develop.sentry.dev/sdk/foundations/trace-propagation/): traces
# continued or begun in isolation scopes of their own, and the headers for
# outgoing requests

sub continue_trace ($class, $headers, $cb) {
  return _in_trace(sub ($scope) { $scope->continue_trace($headers) }, $cb);
}

sub new_trace ($class, $cb) {
  return _in_trace(sub ($scope) { $scope->set_new_propagation_context }, $cb);
}

# $cb in an isolation scope whose trace $begin sets. A span of the
# enclosing code would take precedence over the trace.
sub _in_trace ($begin, $cb) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {
    $_->set_span(undef)->set_transaction_name(undef)
      for $scope, Sentry::Scope->get_current_scope;
    $begin->($scope);
    return $cb->($scope);
  });
}

sub traceparent ($class) {
  return undef if !Sentry::Scope->get_client->is_active;
  my ($trace_parent) = Sentry::Scope->trace_propagation;
  return $trace_parent;
}

sub baggage ($class) {
  return undef if !Sentry::Scope->get_client->is_active;
  my (undef, $sampling_context) = Sentry::Scope->trace_propagation;
  return Sentry::Internal::Tracing::Baggage::with_sentry_entries(undef,
    $sampling_context);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::Propagation - Internal: the trace propagation API of Sentry::SDK

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
logic behind L<Sentry::SDK/"continue_trace">, L<Sentry::SDK/"new_trace">
and L<Sentry::SDK/"get_traceparent, get_baggage">.

=cut
