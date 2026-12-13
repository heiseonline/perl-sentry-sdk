package Sentry::Internal::Client::EventPipeline::Failure;
use Sentry::Internal::Base -base;

# Who failed with what, the detail of an event dropped as callback_error or
# internal_sdk_error: the log names the processor or hook, not only the
# step
has culprit => (required => true);
has error => (required => true);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::EventPipeline::Failure - Internal: code that failed on an event

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
detail of a L<Sentry::Result> failure of a step of
L<Sentry::Internal::Client::EventPipeline> whose code died: the C<culprit>
(a processor, a hook or the step) and its C<error>.

=cut
