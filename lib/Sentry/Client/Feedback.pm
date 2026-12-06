package Sentry::Client::Feedback;
use Sentry::Base;

use Sentry::Logger   qw(logger);
use Sentry::Severity ();

# https://develop.sentry.dev/sdk/telemetry/feedbacks/
use constant _FIELDS => {
  associated_event_id => 'associated_event_id',
  email               => 'contact_email',
  message             => 'message',
  name                => 'name',
  url                 => 'url',
};

# Sentry rejects longer messages
use constant _MAX_LENGTH => 4096;

# The feedback event of the application's fields. Unknown fields are left
# out with a warning; whether it can be sent is decided as it is sent (see
# validated), after the hooks.
sub event ($class, $feedback) {
  my %feedback = $feedback->%*;
  if (my @unknown = sort grep { !_FIELDS->{$_} } keys %feedback) {
    logger->warn("Ignoring unknown feedback fields @unknown");
    delete @feedback{@unknown};
  }

  return {
    type     => 'feedback',
    level    => Sentry::Severity->Info,
    contexts => {
      feedback => {
        map  { (_FIELDS->{$_} => "$feedback{$_}") }
        grep { defined $feedback{$_} } keys %feedback
      }
    },
  };
}

# https://develop.sentry.dev/sdk/telemetry/feedbacks/#input-validation:
# the event as it is sent, with the associated event id in the form Sentry
# takes, or undef and why it cannot be sent
sub validated ($class, $event) {
  my $contexts = $event->{contexts};
  my $feedback = ref $contexts eq 'HASH' && $contexts->{feedback};
  return (undef, 'it has no feedback context') if ref $feedback ne 'HASH';

  my $message = $feedback->{message};
  return (undef, 'it has no message')
    if !defined $message || ref $message || $message !~ /\S/;
  return (undef,
        'its message is longer than '
      . _MAX_LENGTH
      . ' characters, which Sentry rejects')
    if length $message > _MAX_LENGTH;

  my $associated = $feedback->{associated_event_id};
  return $event if !defined $associated;
  my $id = ref $associated ? '' : $associated =~ tr/-//dr;
  return (undef, "its associated_event_id '$associated' is no event id")
    if $id !~ /\A[0-9a-fA-F]{32}\z/;
  return {
    $event->%*,
    contexts => {
      $contexts->%*,
      feedback => { $feedback->%*, associated_event_id => lc $id }
    },
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Client::Feedback - Internal: the event of user feedback

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<< Sentry::Client::Feedback->event(\%feedback) >> returns the feedback
event of the fields of L<Sentry::SDK/"capture_feedback">;
C<< Sentry::Client::Feedback->validated($event) >> returns the event as
it can be sent, or C<undef> and the reason why it cannot (no message, a
message of more than 4096 characters, an associated event id that is
none).

=cut
