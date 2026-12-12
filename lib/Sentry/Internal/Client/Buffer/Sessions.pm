package Sentry::Internal::Client::Buffer::Sessions;
use Sentry::Internal::Base 'Sentry::Internal::Client::Buffer';

use List::Util                                  qw(none);
use Sentry::Envelope::Item                      ();
use Sentry::Internal::ReleaseHealth::Session    qw(REQUEST);
use Sentry::Internal::ReleaseHealth::Aggregates ();

# Spec: telemetry/sessions/#pre-aggregation. Ended sessions wait here until
# they are sent, those of requests as counts per release, minute and user (the
# protocol's bucket, which the crash-free rate of users needs), at most a
# minute. Sent at the end of a request only when due: counting requests is
# what the waiting is for. A transport whose sender process counts them
# gets them at once, see hands_over_at_once. Application sessions wait with
# their state as it is when sent: the update of a program's start then
# says whether it serves requests after all.

has interval =>
  (default => Sentry::Internal::ReleaseHealth::Aggregates::INTERVAL);
has sends_at_request_end => (default => !!0);

has _sessions => (is => 'rw', default => sub { [] });    # application sessions
has _aggregates => (
  is      => 'lazy',
  default => sub { Sentry::Internal::ReleaseHealth::Aggregates->new }
);

sub keep ($self, $session) {
  if ($session->mode eq REQUEST) {
    $self->_aggregates->add_session($session);
  } else {
    my $sessions = $self->_sessions;
    push $sessions->@*, $session if none { $_ == $session } $sessions->@*;
  }
  return;
}

# A program's session another client goes on with: that one sends it. No
# forget_parent: a session of this process is never among those inherited,
# which every reader forgets first. The count and age stay those of all
# kept: without max_items they can only send the rest early.
sub drop ($self, $session) {
  my @kept = grep { $_ != $session } $self->_sessions->@*;
  $self->_sessions(\@kept);
  $self->clear if !@kept && $self->_aggregates->is_empty;
  return;
}

# The sender process counts them on and sends them every minute, also while
# this process waits for its next request without thread or event loop.
# The start of a program waits all the same.
sub hands_over_at_once ($self, $sender, $session) {
  return $session->is_ended && $sender->aggregates_sessions;
}

# A session item per application session, a sessions item per release and
# environment
sub envelope_items ($self) {
  return (
    (
      map  { Sentry::Envelope::Item->new(type => 'session', payload => $_) }
      grep {defined}
      map  { $_->may_be_sent ? $_->take_update : undef } $self->_sessions->@*
    ),
    map { Sentry::Envelope::Item->new(type => 'sessions', payload => $_) }
      $self->_aggregates->payloads
  );
}

sub forget ($self) {
  $self->_sessions([]);
  $self->_aggregates->clear;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Buffer::Sessions - Internal: sessions waiting to be sent

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Internal::Client::Buffer> keeping the sessions of a client to
send: application sessions as C<session> items of their latest state
(also of one still running), the ended request sessions counted per
release, environment, minute and user as C<sessions> items (see
L<session aggregates|https://develop.sentry.dev/sdk/telemetry/sessions/#session-aggregates-payload>).

=cut
