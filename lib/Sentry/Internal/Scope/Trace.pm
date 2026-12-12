package Sentry::Internal::Scope::Trace;
use Sentry::Internal::Base;

use Sentry::Internal::Logger                      qw(logger);
use Sentry::Internal::Process                     ();
use Sentry::Internal::Tracing::PropagationContext ();

# https://develop.sentry.dev/sdk/foundations/trace-propagation/

# The trace of a unit of work (e.g. a request), see
# Sentry::Internal::Tracing::PropagationContext. Read from the isolation
# scope; integrations call continue_trace or set_new_propagation_context
# where a new unit of work begins. A forked child (e.g. a prefork worker)
# is a unit of work of its own: outside of requests, its events must not
# join the trace of its parent and siblings. A trace the parent continued
# (e.g. from SENTRY_TRACE) goes on in the child.
sub propagation_context ($scope, @value) {
  if (@value) {
    $scope->{propagation_context} = $value[0];
    $scope->trace_owner(Sentry::Internal::Process->id)
      if defined $scope->trace_owner;
    return $scope;
  }

  my $context = $scope->{propagation_context};
  my $owner   = $scope->trace_owner;
  if (defined $owner && !Sentry::Internal::Process->owns($owner)) {
    $scope->trace_owner(Sentry::Internal::Process->id);
    undef $context if $context && !$context->is_continued;
  }
  return $scope->{propagation_context} = $context
    // Sentry::Internal::Tracing::PropagationContext->new;
}

# The trace of incoming headers, or a new one if there is none (or none to
# continue)
sub continued ($headers, $core) {
  my $options = $core->get_options;
  my $class   = 'Sentry::Internal::Tracing::PropagationContext';
  return $class->from_headers(
    $headers,
    org_id         => $core->org_id,
    strict         => $options->strict_trace_continuation,
    trust_sampling => $options->trust_incoming_sampling,
  )->value_or(
    sub ($reason, $detail) {
      logger->log(
        "Not continuing the incoming trace: $reason"
          . (defined $detail ? ": $detail" : ''), $class
        )
        if $reason ne Sentry::Internal::Tracing::PropagationContext::NO_HEADER;
      return $class->new;
    }
  );
}

# What events and outgoing requests carry of the trace: the span while
# tracing is enabled, else the propagation context. The spans of disabled
# tracing would pass on a sampling decision nobody made.
sub of ($options, $span, $propagation_context) {
  return $span && $options->is_tracing_enabled ? $span : $propagation_context;
}

# The trace the events of a scope are linked by, under the options of
# the client
sub of_events ($scope, $options) {
  return of($options, $scope->span, $scope->propagation_context);
}

# The dynamic sampling context of that trace if it is the one of
# $trace_id, for the envelope header of an event linked by it. Compared by
# the trace, not by the context: an incoming one may spell the trace id in
# upper case.
sub dynamic_sampling_context_of ($scope, $core, $trace_id) {
  my $trace = of_events($scope, $core->get_options);
  return undef
    if !defined $trace_id || $trace->get_trace_context->{trace_id} ne $trace_id;
  return $trace->dynamic_sampling_context($core);
}

# The ids logs and metrics are linked by: the trace, and the span if one
# is active
sub ids ($scope, $options) {
  my $span  = $options->is_tracing_enabled ? $scope->span : undef;
  my $trace = $span // $scope->propagation_context;
  return ("@{[ $trace->trace_id ]}",
    $span && $span->is_recording ? "@{[ $span->span_id ]}" : undef);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::Trace - Internal: the trace of scopes

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Which
trace the data of a L<Sentry::Scope> belongs to: the propagation context
of its unit of work, or its span while tracing is enabled.

=head1 FUNCTIONS

=head2 propagation_context

The accessor of L<Sentry::Scope/"propagation_context">: a forked child
gets a trace of its own, unless the parent continued one.

=head2 continued

  my $context = Sentry::Internal::Scope::Trace::continued($headers, $core);

The propagation context continuing the trace of incoming headers, as the
options of the client of the C<Sentry::Internal::Client::Core> allow, or a
new one.

=head2 of

  my $trace = Sentry::Internal::Scope::Trace::of($options, $span, $context);

The span while tracing is enabled, else the propagation context.

=head2 of_events

The trace the events of a scope are linked by.

=head2 dynamic_sampling_context_of

See L<Sentry::Scope/"dynamic_sampling_context_of">.

=head2 ids

The trace id, and the span id while a recorded span is active, as
strings.

=cut
