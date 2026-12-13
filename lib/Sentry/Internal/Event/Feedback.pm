package Sentry::Internal::Event::Feedback;
use Sentry::Internal::Base 'Sentry::Internal::Event';

use Sentry::Internal::Id::Event                ();
use Sentry::Internal::ItemType                 ();
use Sentry::Internal::Logger                   ();
use Sentry::Internal::Transport::ClientReports qw(INVALID);
use Sentry::Result                             ();
use Sentry::Severity                           ();

# User feedback: a feedback item, its fields in the feedback context
# (https://develop.sentry.dev/sdk/telemetry/feedbacks/#feedback-payload)

sub implied_fields ($class) { return (type => 'feedback') }

sub item_type ($self) {Sentry::Internal::ItemType::FEEDBACK}

# https://develop.sentry.dev/sdk/telemetry/feedbacks/#capture-feedback
use constant _FIELDS => { map { ($_ => 1) }
    qw(message contact_email name url associated_event_id replay_id) };

# The feedback of capture_feedback. Unknown fields are left out with a
# warning; whether it can be sent is decided as it is sent (see validate),
# after the hooks.
sub from_feedback ($class, $feedback) {
  my %feedback = $feedback->%*;
  if (my @unknown = sort grep { !_FIELDS->{$_} } keys %feedback) {
    Sentry::Internal::Logger::logger()
      ->warn("Ignoring unknown feedback fields @unknown");
    delete @feedback{@unknown};
  }

  return $class->new(
    level    => Sentry::Severity::INFO,
    contexts => {
      feedback => {
        map  { ($_ => "$feedback{$_}") }
        grep { defined $feedback{$_} } keys %feedback
      }
    },
  );
}

# The feedback context, empty if there is none
sub feedback ($self) {
  my $feedback = ($self->contexts // {})->{feedback};
  return ref $feedback eq 'HASH' ? $feedback : {};
}

# Sentry rejects longer messages
use constant _MAX_LENGTH => 4096;

# https://develop.sentry.dev/sdk/telemetry/feedbacks/#client-side-input-validation:
# the feedback as it is sent, with the associated event id in the form
# Sentry takes; feedback that cannot be sent fails as invalid, the reason of
# the client reports, telling why
sub validate ($self) {
  my $feedback = ($self->contexts // {})->{feedback};
  return Sentry::Result->fail(INVALID, 'it has no feedback context')
    if ref $feedback ne 'HASH';

  my $message = $feedback->{message};
  return Sentry::Result->fail(INVALID, 'it has no message')
    if !defined $message || ref $message || $message !~ /\S/;
  return Sentry::Result->fail(INVALID,
        'its message is longer than '
      . _MAX_LENGTH
      . ' characters, which Sentry rejects')
    if length $message > _MAX_LENGTH;

  my $associated = $feedback->{associated_event_id};
  return Sentry::Result->ok($self) if !defined $associated;
  my $id = Sentry::Internal::Id::Event->parse($associated)
    // return Sentry::Result->fail(INVALID,
      "its associated_event_id '$associated' is no event id");
  return Sentry::Result->ok($self->update(
    contexts => {
      $self->contexts->%*,
      feedback => { $feedback->%*, associated_event_id => $id->to_string }
    }
  ));
}

# The message has the limit of the spec (see validate), not
# max_value_length
sub normalize ($self, $normalizer) {
  my $message = $self->feedback->{message};
  $self->SUPER::normalize($normalizer);
  return $self if !defined $message || ref $message;
  return $self->update(
    contexts => {
      $self->contexts->%*,
      feedback => { $self->feedback->%*, message => $message }
    }
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Event::Feedback - Internal: user feedback on its way through the client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Internal::Event> of the item type C<feedback>.
C<< Sentry::Internal::Event::Feedback->from_feedback(\%feedback) >> makes it of the
fields of L<Sentry::SDK/"capture_feedback">; C<validate> returns a
L<Sentry::Result>: it as it can be sent, or the failure C<invalid> with
why it cannot as detail (no message, a message of more than 4096
characters, an associated event id that is none).

=cut
