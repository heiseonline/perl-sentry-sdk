package Sentry::Internal::Tracing::Sampling;
use Sentry::Internal::Base;

use Exporter                                  qw(import);
use Scalar::Util                              qw(looks_like_number);
use Sentry::Internal::Logger                  qw(logger);
use Sentry::Options                           ();
use Sentry::Internal::Tracing::SamplingMethod ();
use Sentry::Internal::Transport::ClientReports
  qw(BACKPRESSURE CALLBACK_ERROR SAMPLE_RATE);
use Sentry::Internal::Try   qw(try_catch);
use Sentry::Internal::Value qw(without_empty);

our @EXPORT_OK = qw(decide_sampling);

# https://develop.sentry.dev/sdk/telemetry/traces/#sampling
# The sampling decision of a root span, made when it starts. %root: name,
# attributes, propagation_context (its trace), sampling_context (given by
# integrations for traces_sampler), downsample_factor (under backpressure
# the rate is divided by 2 to its power, see
# Sentry::Internal::Client::Backpressure). Returns sampled, sample_rate,
# sampling_method and the discard reason of the client reports if not
# sampled (none while tracing is disabled).
#
# traces_sampler takes precedence over the decision of an incoming trace,
# which takes precedence over traces_sample_rate. A sampler returning
# default_sample_rate decides as if there was none.
# Spec: telemetry/traces/#sampling
sub decide_sampling ($options, %root) {
  return (sampled => !!0) if !Sentry::Options->is_tracing_enabled($options);

  my $propagation    = $root{propagation_context};
  my $parent_sampled = $propagation->parent_sampled;
  my $default        = _default_sample_rate($options, $propagation);
  my ($sample_rate, $method, $reason);
  if (my $sampler = $options->{traces_sampler}) {
    ($sample_rate, my $failed) = _sampler_rate(
      $sampler,
      {
        ($root{attributes} // {})->%*, ($root{sampling_context} // {})->%*,
        parent_sampled      => $parent_sampled,
        parent_sample_rate  => $propagation->parent_sample_rate,
        default_sample_rate => $default,
        transaction_context => _transaction_context(\%root, $parent_sampled),
      }
    );
    $method = Sentry::Internal::Tracing::SamplingMethod->Sampler;
    $reason = CALLBACK_ERROR if $failed;
    undef $method if !$failed && $sample_rate == $default;
  }
  if (!defined $method) {
    return _inherited($root{name}, $parent_sampled) if defined $parent_sampled;
    $sample_rate = $default;
    $method      = Sentry::Internal::Tracing::SamplingMethod->Rate;
  }

  my %decision = (sample_rate => $sample_rate, sampling_method => $method);
  if (!$sample_rate) {
    logger->log(
      "Not sampling '$root{name}': traces_sampler returned 0 or traces_sample_rate is 0",
      'Tracing'
    );
    return (%decision, sampled => !!0, reason => $reason // SAMPLE_RATE);
  }

  # Lowered by backpressure (Spec: telemetry/traces/#backpressure), also
  # in the dynamic sampling context
  my $downsampled = $sample_rate / 2**($root{downsample_factor} // 0);
  $decision{sample_rate} = $downsampled;

  # sample_rand is in [0, 1), so a rate of 1 keeps every trace. Being the
  # same for the whole trace, services with the same rate keep the same
  # traces.
  my $sample_rand = $propagation->sample_rand;
  return (%decision, sampled => !!1) if $sample_rand < $downsampled;

  # Backpressure only where the rate alone would have kept it
  # Spec: telemetry/traces/backpressure/#client-report
  if ($sample_rand < $sample_rate) {
    logger->log("Not sampling '$root{name}' because of backpressure",
      'Tracing');
    return (%decision, sampled => !!0, reason => BACKPRESSURE);
  }
  logger->log(
    "Not sampling '$root{name}': not in the random sample (rate $downsampled)",
    'Tracing'
  );
  return (%decision, sampled => !!0, reason => SAMPLE_RATE);
}

# The rate without traces_sampler: of an incoming decision, which is
# inherited (the rate the caller sampled with, else 1 or 0), else
# traces_sample_rate, else none
sub _default_sample_rate ($options, $propagation) {
  my $sampled = $propagation->parent_sampled;
  return $options->{traces_sample_rate}   // 0 if !defined $sampled;
  return $propagation->parent_sample_rate // ($sampled ? 1 : 0);
}

# Fully, as the spec of trace propagation demands: neither sample_rand nor
# backpressure may break the trace
sub _inherited ($name, $sampled) {
  my %decision = (
    sampled         => !!$sampled,
    sample_rate     => $sampled ? 1 : 0,
    sampling_method => Sentry::Internal::Tracing::SamplingMethod->Inheritance,
  );
  return %decision if $sampled;
  logger->log("Not sampling '$name': the incoming trace is not sampled",
    'Tracing');
  return (%decision, reason => SAMPLE_RATE);
}

# What traces_sampler gets of the root span as transaction_context: name,
# op, source, origin, ids and the attributes known at its start (data)
# Spec: telemetry/traces/#sampling-context
sub _transaction_context ($root, $parent_sampled) {
  my $attributes  = $root->{attributes} // {};
  my $propagation = $root->{propagation_context};
  return without_empty({
    name           => $root->{name},
    op             => $attributes->{'sentry.op'},
    source         => $attributes->{'sentry.segment.name.source'},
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
# included) samples nothing, with a warning, as do errors of the
# application's sampler. Returns the rate and whether the sampler failed.
sub _sampler_rate ($sampler, $sampling_context) {
  my $failed;
  my $rate = try_catch(
    sub { scalar $sampler->($sampling_context) },
    sub ($error) {
      logger->error("traces_sampler failed, not sampling: $error");
      $failed = !!1;
      return 0;
    }
  );
  return (0+ $rate, $failed)
    if defined $rate
    && !ref $rate
    && looks_like_number($rate)
    && $rate >= 0
    && $rate <= 1;

  logger->warn('traces_sampler returned no number from 0 to 1, not sampling: '
      . (!defined $rate ? 'undef' : ref $rate ? ref $rate : "'$rate'"));
  return (0, $failed);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::Sampling - Internal: the sampling decision of a root span

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<decide_sampling($options, %root)> decides whether the span tree of a
root span is recorded, see L<Sentry::SDK/"traces_sample_rate"> and
L<Sentry::SDK/"traces_sampler">.

=cut
