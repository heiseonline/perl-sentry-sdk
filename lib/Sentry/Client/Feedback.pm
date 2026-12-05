package Sentry::Client::Feedback;
use Sentry::Base;

use Sentry::Logger   qw(logger);
use Sentry::Severity ();
use Sentry::Util     qw(truncate);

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

# The feedback event of the application's fields, undef if it cannot be
# sent. What can be repaired is, with a warning: feedback is typed by a
# user, it must not be lost over a detail.
sub event ($class, $feedback) {
  my %feedback = $feedback->%*;
  if (my @unknown = sort grep { !_FIELDS->{$_} } keys %feedback) {
    logger->warn("Ignoring unknown feedback fields @unknown");
    delete @feedback{@unknown};
  }
  if (!defined $feedback{message} || $feedback{message} !~ /\S/) {
    logger->warn('Dropping feedback without message');
    return undef;
  }
  if (length $feedback{message} > _MAX_LENGTH) {
    logger->warn('Cutting the feedback message at '
        . _MAX_LENGTH
        . ' characters, Sentry rejects longer ones');
    $feedback{message} = truncate("$feedback{message}", _MAX_LENGTH);
  }
  if (defined $feedback{associated_event_id}) {
    my $id = $feedback{associated_event_id} =~ tr/-//dr;
    if ($id =~ /\A[0-9a-fA-F]{32}\z/) {
      $feedback{associated_event_id} = lc $id;
    } else {
      logger->warn(
        "Ignoring associated_event_id '$feedback{associated_event_id}': no event id"
      );
      delete $feedback{associated_event_id};
    }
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

1;

=encoding utf8

=head1 NAME

Sentry::Client::Feedback - Internal: the event of user feedback

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<< Sentry::Client::Feedback->event(\%feedback) >> returns the feedback
event of the fields of L<Sentry::SDK/"capture_feedback">, or C<undef>
(with a warning) if it has no message.

=cut
