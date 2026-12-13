package Sentry::Internal::Tracing::SamplingMethod;
use Sentry::Internal::Base -base;

sub Sampler {
  'client_sampler';
}
sub Rate {
  'client_rate';
}
sub Inheritance {
  'inheritance';
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::SamplingMethod - Internal: how the sampling decision of a trace was made

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
values of L<Sentry::Tracing::Span>'s C<sampling_method> (of root spans):
C<Sampler> (L<Sentry::SDK/"traces_sampler">), C<Rate>
(L<Sentry::SDK/"traces_sample_rate">) and C<Inheritance> (the incoming
trace's decision).

=cut
