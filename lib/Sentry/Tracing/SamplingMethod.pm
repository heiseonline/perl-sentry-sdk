package Sentry::Tracing::SamplingMethod;
use Sentry::Base -base;

sub Explicit    {'explicitly_set'}
sub Sampler     {'client_sampler'}
sub Rate        {'client_rate'}
sub Inheritance {'inheritance'}

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::SamplingMethod - Internal: how a transaction's sampling decision was made

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
values of L<Sentry::Tracing::Transaction>'s C<sampling_method>:
C<Explicit> (given to L<Sentry::SDK/"start_transaction">), C<Sampler>
(unused until there is a sampler callback), C<Rate>
(L<Sentry::SDK/"traces_sample_rate">) and C<Inheritance> (the incoming
trace's decision).

=cut
