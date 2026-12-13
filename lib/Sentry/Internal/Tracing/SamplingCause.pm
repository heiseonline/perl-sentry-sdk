package Sentry::Internal::Tracing::SamplingCause;
use Sentry::Internal::Base 'Sentry::Internal::Enum';

use Sentry::Internal::Transport::ClientReports ();

# The discard reason of the client reports of a trace not sampled for this
# cause; none while tracing is disabled
has 'discard_reason';

# Why a trace is sampled or not, see Sentry::Internal::Tracing::Sampling
use constant {
  TRACING_DISABLED => __PACKAGE__->instance(
    'tracing is disabled',
    discard_reason => undef,
  ),
  IGNORE_SPANS => __PACKAGE__->instance(
    'ignore_spans',
    discard_reason => Sentry::Internal::Transport::ClientReports::IGNORED,
  ),
  HEALTH_CHECK => __PACKAGE__->instance(
    'health check',
    discard_reason => Sentry::Internal::Transport::ClientReports::IGNORED,
  ),
  TRACES_SAMPLER => __PACKAGE__->instance(
    'traces_sampler',
    discard_reason => Sentry::Internal::Transport::ClientReports::SAMPLE_RATE,
  ),
  SAMPLER_FAILED => __PACKAGE__->instance(
    'traces_sampler failed',
    discard_reason => Sentry::Internal::Transport::ClientReports::CALLBACK_ERROR,
  ),
  SAMPLER_RETURNED_NO_RATE => __PACKAGE__->instance(
    'traces_sampler returned no rate',
    discard_reason => Sentry::Internal::Transport::ClientReports::SAMPLE_RATE,
  ),
  INCOMING_DECISION => __PACKAGE__->instance(
    'the incoming trace decided',
    discard_reason => Sentry::Internal::Transport::ClientReports::SAMPLE_RATE,
  ),
  TRACES_SAMPLE_RATE => __PACKAGE__->instance(
    'traces_sample_rate',
    discard_reason => Sentry::Internal::Transport::ClientReports::SAMPLE_RATE,
  ),
  BACKPRESSURE => __PACKAGE__->instance(
    'backpressure',
    discard_reason => Sentry::Internal::Transport::ClientReports::BACKPRESSURE,
  ),
};

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::SamplingCause - Internal: why a trace is sampled or not

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
causes of a L<Sentry::Internal::Tracing::SamplingDecision>, each with the
discard reason of the client reports of the spans of a trace it samples
out: C<TRACING_DISABLED> (none), C<IGNORE_SPANS> and C<HEALTH_CHECK>
(C<ignored>), C<TRACES_SAMPLER>, C<SAMPLER_RETURNED_NO_RATE>,
C<INCOMING_DECISION> and C<TRACES_SAMPLE_RATE> (C<sample_rate>),
C<SAMPLER_FAILED> (C<callback_error>) and C<BACKPRESSURE>
(C<backpressure>).

=cut
