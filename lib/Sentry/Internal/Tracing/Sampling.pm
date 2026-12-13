package Sentry::Internal::Tracing::Sampling;
use Sentry::Internal::Base;

use Exporter                                    qw(import);
use Sentry::Internal::Logger                    qw(logger);
use Sentry::Internal::Tracing::HealthChecks     qw(is_health_check);
use Sentry::Internal::Tracing::IgnoreSpans      ();
use Sentry::Internal::Tracing::SamplingCause    ();
use Sentry::Internal::Tracing::SamplingDecision ();
use Sentry::Internal::Tracing::SamplingMethod   ();
use Sentry::Internal::TransactionSource         ();
use Sentry::Internal::Try                       qw(try_catch);
use Sentry::Internal::Value                     qw(is_fraction without_empty);
use Sentry::Result                              ();

our @EXPORT_OK = qw(decide_sampling root_ignore_cause);

# Why a root span of that name and attributes is not recorded whatever
# the sampling, if it is not: ignore_spans, or a health check unless
# trace_health_checks
sub root_ignore_cause ($options, $name, $attributes) {
  return Sentry::Internal::Tracing::SamplingCause::IGNORE_SPANS
    if Sentry::Internal::Tracing::IgnoreSpans->in_options($options, $name,
      $attributes);
  return Sentry::Internal::Tracing::SamplingCause::HEALTH_CHECK
    if !$options->trace_health_checks && is_health_check($name);
  return undef;
}

# https://develop.sentry.dev/sdk/telemetry/traces/#sampling
# The sampling decision of a root span (a
# Sentry::Internal::Tracing::SamplingDecision), made when it starts. %root:
# name, attributes, propagation_context (its trace), sampling_context
# (given by integrations for traces_sampler), downsample_factor (under
# backpressure the rate is divided by 2 to its power, see
# Sentry::Internal::Client::Backpressure).
#
# Ignored root spans are not sampled: traces_sampler never sees them.
# traces_sampler takes precedence over the decision of an incoming trace,
# which takes precedence over traces_sample_rate. A sampler returning
# default_sample_rate decides as if there was none.
sub decide_sampling ($options, %root) {
  my $root = \%root;
  return Sentry::Internal::Tracing::SamplingDecision::UNTRACED
    if !$options->is_tracing_enabled;
  my $ignored = root_ignore_cause($options, $root->@{qw(name attributes)});
  return Sentry::Internal::Tracing::SamplingDecision->of(!!0, $ignored)
    if $ignored;

  my $propagation    = $root->{propagation_context};
  my $parent_sampled = $propagation->parent_sampled;
  my $default        = _default_sample_rate($options, $propagation);
  my ($sample_rate, $method, $cause);
  if (my $sampler = $options->traces_sampler) {
    my $returned = _sampler_rate(
      $sampler,
      {
        ($root->{attributes}       // {})->%*,
        ($root->{sampling_context} // {})->%*,
        parent_sampled      => $parent_sampled,
        parent_sample_rate  => $propagation->parent_sample_rate,
        default_sample_rate => $default,
        transaction_context => _transaction_context($root, $parent_sampled),
      }
    );
    $method = Sentry::Internal::Tracing::SamplingMethod->Sampler;
    if ($returned->is_ok) {
      $sample_rate = $returned->value;
      $cause       = Sentry::Internal::Tracing::SamplingCause::TRACES_SAMPLER;
    } else {
      $cause
        = Sentry::Internal::Tracing::SamplingCause->parse($returned->reason);
      return Sentry::Internal::Tracing::SamplingDecision->of(!!0, $cause, 0,
        $method)
        if $cause == Sentry::Internal::Tracing::SamplingCause::SAMPLER_FAILED;

      # No rate counts as 0, which may be the default
      $sample_rate = 0;
    }
    undef $method if $sample_rate == $default;
  }
  if (!defined $method) {
    return _inherited($parent_sampled) if defined $parent_sampled;
    $sample_rate = $default;
    $method      = Sentry::Internal::Tracing::SamplingMethod->Rate;
    $cause       = Sentry::Internal::Tracing::SamplingCause::TRACES_SAMPLE_RATE;
  }
  return Sentry::Internal::Tracing::SamplingDecision->of(!!0, $cause,
    $sample_rate, $method)
    if !$sample_rate;

  # Lowered by backpressure (Spec: telemetry/traces/#backpressure), also
  # in the dynamic sampling context
  my $downsampled = $sample_rate / 2**($root->{downsample_factor} // 0);

  # sample_rand is in [0, 1), so a rate of 1 keeps every trace. Being the
  # same for the whole trace, services with the same rate keep the same
  # traces. Backpressure only where the rate alone would have kept it.
  # Spec: telemetry/traces/backpressure/#client-report
  my $sample_rand = $propagation->sample_rand;
  $cause = Sentry::Internal::Tracing::SamplingCause::BACKPRESSURE
    if $sample_rand >= $downsampled && $sample_rand < $sample_rate;
  return Sentry::Internal::Tracing::SamplingDecision->of(
    $sample_rand < $downsampled,
    $cause, $downsampled, $method);
}

# The rate without traces_sampler: of an incoming decision, which is
# inherited (the rate the caller sampled with, else 1 or 0), else
# traces_sample_rate, else none
sub _default_sample_rate ($options, $propagation) {
  my $sampled = $propagation->parent_sampled;
  return $options->traces_sample_rate     // 0 if !defined $sampled;
  return $propagation->parent_sample_rate // ($sampled ? 1 : 0);
}

# Fully, as the spec of trace propagation demands: neither sample_rand nor
# backpressure may break the trace
sub _inherited ($sampled) {
  return Sentry::Internal::Tracing::SamplingDecision->of(
    $sampled,
    Sentry::Internal::Tracing::SamplingCause::INCOMING_DECISION,
    $sampled ? 1 : 0,
    Sentry::Internal::Tracing::SamplingMethod->Inheritance,
  );
}

# What traces_sampler gets of the root span as transaction_context: name,
# op, source, origin, ids and the attributes known at its start (data)
# Spec: telemetry/traces/#sampling-context
sub _transaction_context ($root, $parent_sampled) {
  my $attributes  = $root->{attributes} // {};
  my $propagation = $root->{propagation_context};
  return without_empty({
    name   => $root->{name},
    op     => $attributes->{'sentry.op'},
    source =>
      $attributes->{ +Sentry::Internal::TransactionSource::ATTRIBUTE },
    origin         => $attributes->{'sentry.origin'},
    data           => { $attributes->%* },
    parent_sampled => $parent_sampled,
    trace_id       => "@{[ $propagation->trace_id ]}",
    $propagation->is_continued
    ? (parent_span_id => "@{[ $propagation->parent_span_id ]}")
    : (),
  });
}

# The rate traces_sampler returns: a number from 0 to 1. Anything else
# (undef, booleans, which the spec deprecates for removal, Perl's false
# included) fails with a warning, errors of the application's sampler with
# an error.
sub _sampler_rate ($sampler, $sampling_context) {
  my $failure;
  my $rate = try_catch(
    sub { scalar $sampler->($sampling_context) },
    sub ($error) {
      logger->error("traces_sampler failed, not sampling: $error");
      $failure
        = Sentry::Result->fail(
          Sentry::Internal::Tracing::SamplingCause::SAMPLER_FAILED->value,
          $error);
      return undef;
    }
  );
  return $failure                     if defined $failure;
  return Sentry::Result->ok(0+ $rate) if is_fraction($rate);

  my $shown = !defined $rate ? 'undef' : ref $rate ? ref $rate : "'$rate'";
  logger->warn(
    "traces_sampler returned no number from 0 to 1, not sampling: $shown");
  return Sentry::Result->fail(
    Sentry::Internal::Tracing::SamplingCause::SAMPLER_RETURNED_NO_RATE->value,
    $shown
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::Sampling - Internal: the sampling decision of a root span

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<decide_sampling($options, %root)> decides whether the span tree of a
root span is recorded, see L<Sentry::SDK/"traces_sample_rate"> and
L<Sentry::SDK/"traces_sampler">, and returns a
L<Sentry::Internal::Tracing::SamplingDecision>.
C<root_ignore_cause($options, $name, \%attributes)> is the
L<Sentry::Internal::Tracing::SamplingCause> a root span is not recorded
for whatever the sampling (C<ignore_spans>, a health check), if any.

=cut
