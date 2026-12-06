package Sentry::Internal::Client::EventPipeline::Failure;
use Sentry::Internal::Base -base;

use Scalar::Util qw(blessed);

# What a processor died with, thrown on by its step: the log names the
# processor, not only the step
has culprit => sub { die 'culprit is required' };
has error   => sub { die 'error is required' };

# Who failed and why: the processor, else the step
sub of ($class, $error, $step) {
  return blessed $error
    && $error->isa($class) ? ($error->culprit, $error->error) : ($step, $error);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::EventPipeline::Failure - Internal: a processor that failed

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Thrown
by the processor steps of L<Sentry::Internal::Client::EventPipeline> with the name
of the processor (C<culprit>) and its C<error>;
C<< Sentry::Internal::Client::EventPipeline::Failure->of($error, $step) >> returns
who failed and why, the step itself for other errors.

=cut
