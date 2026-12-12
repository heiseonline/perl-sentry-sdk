package Sentry::Internal::Tracing::SpanStart;
use Sentry::Internal::Base;

use Sentry::Internal::Client::Cores               ();
use Sentry::Internal::Logger                      qw(logger);
use Sentry::Internal::Tracing::HealthChecks       qw(is_health_check);
use Sentry::Internal::Tracing::IgnoreSpans        ();
use Sentry::Internal::Tracing::PropagationContext ();
use Sentry::Internal::TransactionSource           ();
use Sentry::Internal::Tracing::Sampling           qw(decide_sampling);
use Sentry::Internal::Transport::ClientReports    ();
use Sentry::Tracing::NoopSpan                     ();
use Sentry::Tracing::Span                         ();

# https://develop.sentry.dev/sdk/telemetry/spans/#starting-spans
# A child of parent_span if given, of the active span if not, a root span
# if there is none (or parent_span is undef). A root span joins the trace
# its isolation scope continues (e.g. of an incoming request), or the one
# given by an integration; others start a trace of their own: a process
# starting one per job must not put all into one trace. Spans matching
# ignore_spans, root spans of health checks (unless trace_health_checks)
# and those of traces not sampled are not recorded.
#
# Sentry::Scope is loaded already: it calls this.
#
# $client: of the call starting it (an integration's, see
# Sentry::Internal::CallContext), whose options decide (e.g. ignore_spans)
# and which sends it, even if it ends after the application changed
# clients
sub start ($scope, $options, $client = Sentry::Scope->get_client) {
  my %options = $options->%*;
  my $parent
    = exists $options{parent_span}
    ? delete $options{parent_span}
    : $scope->span // Sentry::Scope->get_active_span;
  my $active     = delete $options{active} // !!1;
  my $links      = delete $options{links}  // [];
  my $name       = delete $options{name}   // '';
  my $attributes = { (delete $options{attributes} // {})->%* };
  my %internal = map { exists $options{$_} ? ($_ => delete $options{$_}) : () }
    qw(propagation_context sampling_context);
  logger->warn("start_span ignores unknown options: @{[ sort keys %options ]}")
    if %options;

  $parent = standing_parent($parent) if $parent;
  my $span
    = $parent
    ? _child_span($client, $parent, $name, $attributes)
    : _root_span($client, $name, $attributes, %internal);
  $span->set_attributes($attributes)->add_links($links) if $span->is_recording;
  return $span->started_by($client)
    ->start_in(Sentry::Scope->get_isolation_scope, $scope, $active);
}

# A span ignored stands in for its parent
sub standing_parent ($parent) {
  $parent = $parent->parent while $parent->can('parent') && $parent->parent;
  return $parent;
}

# For instrumented calls in a tree that is not recorded: a child of
# $parent (whose standing_parent does not record), started without
# describing it. It records nothing, counts as discarded when it ends and
# passes the trace on, as any span of the tree.
sub start_unrecorded ($scope, $parent, $active,
  $client = Sentry::Scope->get_client) {
  return _unrecorded_child($parent)
    ->started_by($client)
    ->start_in(Sentry::Scope->get_isolation_scope, $scope, $active);
}

sub _unrecorded_child ($parent) {
  my $root = $parent->root_span;
  return Sentry::Tracing::NoopSpan->in_tree_of($root);
}

sub _child_span ($client, $parent, $name, $attributes) {
  return _unrecorded_child($parent) if !$parent->is_recording;
  my $root = $parent->root_span;
  return Sentry::Tracing::NoopSpan->new(
    parent => $parent,
    reason => Sentry::Internal::Transport::ClientReports::IGNORED
    )
    if $root->is_ignored
    || _is_ignored($client->get_options, $name, $attributes);
  return $parent->new_child($name);
}

# %internal: propagation_context (the trace of an integration's unit of
# work) and sampling_context (for traces_sampler)
sub _root_span ($client, $name, $attributes, %internal) {
  my $core = Sentry::Internal::Client::Cores->of($client);
  $core->before_start_root_span;
  my $propagation = $internal{propagation_context};
  my $isolation   = Sentry::Scope->get_isolation_scope;
  $propagation //= $isolation->propagation_context
    if $isolation->propagation_context->is_continued;
  $propagation //= Sentry::Internal::Tracing::PropagationContext->new;
  $attributes->{ +Sentry::Internal::TransactionSource::ATTRIBUTE }
    = Sentry::Internal::TransactionSource->of(
      $attributes->{ +Sentry::Internal::TransactionSource::ATTRIBUTE })->value;

  my $options = $client->get_options;
  if (ignores_root_span($options, $name, $attributes)) {

    # Its trace is not recorded here: callees should not record it either
    return Sentry::Tracing::NoopSpan->new(
      propagation_context => $propagation,
      name                => $name,
      $options->is_tracing_enabled
      ? (
        reason => Sentry::Internal::Transport::ClientReports::IGNORED,
        propagated_sampled => !!0
        )
      : (),
    );
  }

  my %decision = decide_sampling(
    $options,
    name                => $name,
    attributes          => $attributes,
    propagation_context => $propagation,
    sampling_context    => $internal{sampling_context},
    downsample_factor   => $core->downsample_factor,
  );

  $propagation->adopt_sampling_decision(\%decision);

  my %root = (
    propagation_context => $propagation,
    trace_id            => $propagation->trace_id,
    parent_span_id      => $propagation->parent_span_id,
    sample_rate         => $decision{sample_rate},
    sampling_method     => $decision{sampling_method},
  );
  return Sentry::Tracing::Span->new(
    %root,
    name        => $name,
    name_source =>
      $attributes->{ +Sentry::Internal::TransactionSource::ATTRIBUTE }
  ) if $decision{sampled};
  return Sentry::Tracing::NoopSpan->new(
    %root,
    name               => $name,
    reason             => $decision{reason},
    propagated_sampled => defined $decision{reason} ? !!0 : undef,
  );
}

# Also of a root span renamed once started (e.g. a request to its route).
# A request is matched by its path as it starts, so that the services it
# calls get the negative decision; one a route names otherwise (GET
# /users/up for GET /users/:name) is dropped as well.
sub ignores_root_span ($options, $name, $attributes) {
  return _is_ignored($options, $name, $attributes)
    || (!$options->trace_health_checks && is_health_check($name));
}

sub _is_ignored ($options, $name, $attributes) {
  my $patterns = $options->ignore_spans;
  return
       $patterns
    && $patterns->@*
    && Sentry::Internal::Tracing::IgnoreSpans->of($patterns)
    ->matches($name, $attributes);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::SpanStart - Internal: starts spans

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::Scope/"start_span"> does: a child of the parent or active span,
or a root span with its sampling decision; spans not recorded are no-op
spans.

=head1 FUNCTIONS

=head2 start

  my $span = Sentry::Internal::Tracing::SpanStart::start($scope, \%options);

=head2 ignores_root_span

  my $ignored = Sentry::Internal::Tracing::SpanStart::ignores_root_span(
    $options, $name, $attributes);

Whether a root span of that name and attributes is not recorded: by
C<ignore_spans>, or as a health check unless C<trace_health_checks>.

=cut
