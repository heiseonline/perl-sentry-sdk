package Sentry::Internal::Client::EventPipeline::Capture;
use Sentry::Internal::Base -base;

# One event on its way through a client's Sentry::Internal::Client::EventPipeline:
# what its steps share besides the event

# The client capturing it, which process_event of the integrations gets
has client => sub { die 'client is required' };

# A copy of the hint given: steps add to it (the attachments, the data of
# processors), the caller's hash stays as it is
has hint => sub { {} };

# The scope whose data the event gets, the capture context applied (see
# the step capture_context); undef for events captured without scope
has scope => undef;

# Captured by capture_message, see Sentry::Internal::ReleaseHealth::Session/record_event
has is_message => !!0;

# The envelope items of the session update the step session made (a
# crash), sent with the event, or alone if sampling drops it
has session_update => sub { [] };

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::EventPipeline::Capture - Internal: one event in the pipeline

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What the
steps of L<Sentry::Internal::Client::EventPipeline> share while an event passes
them: the C<client> capturing it, the C<hint> (a copy of the one given),
the C<scope>, whether the event C<is_message> and the C<session_update>
to send with it.

=cut
