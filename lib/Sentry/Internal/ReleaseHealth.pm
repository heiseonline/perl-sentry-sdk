package Sentry::Internal::ReleaseHealth;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type                      qw(instance_of);
use Sentry::Envelope::Item                      ();
use Sentry::Internal::AtExit                    ();
use Sentry::Internal::ItemType                  ();
use Sentry::Internal::Logger                    qw(logger);
use Sentry::Internal::ReleaseHealth::Aggregates ();
use Sentry::Internal::ReleaseHealth::Session    qw(APPLICATION CRASHED);

# The release health sessions of a client, see
# https://develop.sentry.dev/sdk/telemetry/sessions/. Ended sessions wait
# in the client's sessions buffer, as does the start of a program.
#
# Sentry takes no update of a session that started more than five days
# before, so long-running programs (daemons, workers) get their session's
# state out while it changes: with each event that changes it, and their
# session lasts at most a day, see renew_application_session.

# Seconds a program's session lasts at most
use constant MAX_APPLICATION_SESSION_AGE => 24 * 60 * 60;

# Seconds the start of a program's session waits, as the sessions buffer
use constant _START_DELAY =>
  Sentry::Internal::ReleaseHealth::Aggregates::INTERVAL;

# The client's options (read-only) and Sentry::Internal::Client::Scheduler
has options   => (required => 1, isa => instance_of('Sentry::Options'));
has scheduler => (isa => instance_of('Sentry::Internal::Client::Scheduler'));

has _application_session => (is => 'rw');

# Set when the client closes: sessions end with it
has _closed => (is => 'rw', default => !!0);

sub close ($self) {
  $self->_closed(!!1);
  return;
}

# A session on $scope, the isolation scope of the program (mode
# application) or a request (mode request). Sessions belong to a release:
# undef without one, and once closed.
sub start_session ($self, $scope, $mode = APPLICATION) {
  my $options = $self->options;
  return undef if $self->_closed || !defined $options->release;

  my $session = Sentry::Internal::ReleaseHealth::Session->start(
    mode        => $mode,
    release     => $options->release,
    environment => $options->environment,
    user        => $scope->user,
  );
  if ($mode eq APPLICATION) {
    $self->end_application_session;
    $self->_application_session($session);
    $self->_send_later($session);
  }
  $scope->set_session($session);
  return $session;
}

# A program's session older than MAX_APPLICATION_SESSION_AGE ends as
# exited, and the program goes on in a new session; called before an event
# is counted and while event loops wait (see send_due of the client core)
sub renew_application_session ($self) {
  my $session = $self->_application_session // return;
  return
    if !$session->belongs_to_this_process
    || !$session->wants_renewal(MAX_APPLICATION_SESSION_AGE);

  $self->capture_session($session->renew);
  $self->_send_later($session);
  return;
}

# Initializing again with the same release and environment (e.g. by a
# framework plugin after the application) continues the session of the
# program. Otherwise the previous client ends it when it is closed: the
# attributes of a session must not change.
sub continue_application_session ($self, $scope, $previous) {
  my $options = $self->options;
  my $session = $previous && $previous->_application_session;
  if ( $session
    && !$session->is_ended
    && $session->belongs_to_this_process
    && defined $options->release
    && $session->release eq $options->release
    && $session->environment eq $options->environment) {
    $previous->_hand_over_application_session;
    $self->_application_session($session);
    $self->_send_later($session);
    $scope->set_session($session);
    return $session;
  }

  $scope->set_session(undef);
  return $self->start_session($scope);
}

# The client of a new init goes on with it, and sends it
sub _hand_over_application_session ($self) {
  my $session = $self->_application_session // return;
  $self->_application_session(undef);
  $self->scheduler->get('sessions')->drop($session) if $self->scheduler;
  return;
}

# A session is sent once: a crashed one was sent when it crashed
sub end_session ($self, $session, $status = undef) {
  return if $session->is_ended;
  $session->end($status);
  $self->capture_session($session);
  return;
}

sub end_application_session ($self, $status = undef) {
  my $session = $self->_application_session // return;
  $self->_application_session(undef);
  $self->end_session($session, $status);
  return;
}

# The event as the session on $scope counts it, see Sentry::Internal::ReleaseHealth::Session's
# record_event. A crash ends the session. Returns the item of the
# program's session if the event changed it, to send in the envelope of the
# event (none for requests, which are counted): the crash must arrive with
# it, also if the process ending loses what follows, and the errors of a
# long-running program in time.
# Spec: telemetry/sessions/#session-updates-and-sending
sub record_event ($self, $scope, $event, %how) {
  my $session = $scope && $scope->session;
  return                           if !$session || $session->is_ended;
  $self->renew_application_session if $session->mode eq APPLICATION;
  my $crashed = $session->record_event($event, %how)->status eq CRASHED;
  $session->end if $crashed;

  if ($session->mode ne APPLICATION) {
    $self->capture_session($session) if $crashed;
    return;
  }
  return if !$self->_may_send($session);

  # Its start waits a minute unless it crashed: by then a program serving
  # requests has told so, and sends no session of its own
  if (!$crashed && !$session->is_sent && $session->age < _START_DELAY) {
    $self->_send_later($session);
    return;
  }
  my $update = $session->take_update // return;
  return Sentry::Envelope::Item->new(
    type    => Sentry::Internal::ItemType::SESSION,
    payload => $update
  );
}

# The start of a program waits to be sent with others, at most a minute
sub _send_later ($self, $session) {
  $self->scheduler->add(sessions => $session)
    if $self->scheduler && $self->_may_send($session);
  return;
}

# Ended sessions wait to be sent with others, at most a minute
sub capture_session ($self, $session) {
  return if !$self->_may_send($session);

  # After the flush at exit, e.g. a request a FastCGI loop left unfinished,
  # which an END block running after the one of Sentry::SDK ends. During
  # the exit steps, the flush follows within shutdown_timeout.
  $self->scheduler->add(
    sessions => $session,
    ${^GLOBAL_PHASE} eq 'END' && !Sentry::Internal::AtExit::is_exiting()
  );
  return;
}

sub _may_send ($self, $session) {
  return !!0 if $self->_closed;
  return !!1 if $session->may_be_sent;
  logger->log('Not sending the session of a web application')
    if $session->belongs_to_this_process;
  return !!0;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::ReleaseHealth - Internal: the sessions of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs the
session methods of C<Sentry::Internal::Client::Core> (C<start_session>,
C<continue_application_session>, C<end_session>,
C<end_application_session>, C<capture_session>), the session update of
its event pipeline (C<record_event>) and C<renew_application_session>,
which ends the session of a program that ran for a day and starts the
next: the session of the
program, one per client, and those of requests, sent through the client's
C<sessions> buffer (see L<Sentry::Internal::Client::Scheduler>). C<close> stops it
from starting or sending sessions once the client is closed.

=cut
