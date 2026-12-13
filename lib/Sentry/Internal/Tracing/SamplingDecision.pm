package Sentry::Internal::Tracing::SamplingDecision;
use Sentry::Internal::Base -base;

use Sentry::Internal::Tracing::SamplingCause  ();
use Sentry::Internal::Tracing::SamplingMethod ();

# Whether the trace of a root span is recorded, and why (a
# Sentry::Internal::Tracing::SamplingCause)
has 'sampled';
has 'cause';

# The rate it was sampled with and how it was decided (see
# Sentry::Internal::Tracing::SamplingMethod), which the root span and the
# dynamic sampling context tell; none for an ignored root span or while
# tracing is disabled
has 'sample_rate';
has 'sampling_method';

# What the spans of a trace sampled out count as in the client reports
has 'discard_reason';

# Every root span is decided, by a few rates in most processes: each
# decision is made once and shared, as none changes. Those of the rates
# traces_sampler returns, which may be any, are made anew.
my %Shared;

use constant _SAMPLER => Sentry::Internal::Tracing::SamplingMethod->Sampler;

# Positional: made for every root span
sub of ($class, $sampled, $cause, $sample_rate = undef, $method = undef) {
  my @decision = (!!$sampled, $cause, $sample_rate, $method);
  return $class->_made(@decision) if ($method // q{}) eq _SAMPLER;
  my $key = join $;, map { $_ // q{} } @decision;
  return $Shared{$key} //= $class->_made(@decision);
}

sub _made ($class, $sampled, $cause, $sample_rate, $method) {
  return $class->new(
    sampled         => $sampled,
    cause           => $cause,
    sample_rate     => $sample_rate,
    sampling_method => $method,
    discard_reason  => $sampled ? undef : $cause->discard_reason,
  );
}

sub UNTRACED () {
  state $untraced = __PACKAGE__->of(!!0,
    Sentry::Internal::Tracing::SamplingCause::TRACING_DISABLED);
  return $untraced;
}

# For the debug log, e.g. "traces_sample_rate (rate 0.25)"
sub explanation ($self) {
  my $rate = $self->sample_rate;
  return $self->cause->value . (defined $rate ? " (rate $rate)" : q{});
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::SamplingDecision - Internal: the sampling decision of a trace

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::Internal::Tracing::Sampling> decides for a root span: whether
its trace is C<sampled>, the C<cause> (a
L<Sentry::Internal::Tracing::SamplingCause>), the C<sample_rate> and the
C<sampling_method>. C<discard_reason> is the reason of the client reports
of a trace sampled out, C<explanation> the cause for the log.
C<< Sentry::Internal::Tracing::SamplingDecision->of($sampled, $cause,
$sample_rate, $sampling_method) >> makes one, shared with the same
decisions made before unless the rate is C<traces_sampler>'s;
C<UNTRACED> is the decision while tracing is disabled.

=cut
