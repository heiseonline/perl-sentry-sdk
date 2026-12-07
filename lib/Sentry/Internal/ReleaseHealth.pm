package Sentry::Internal::ReleaseHealth;
use Sentry::Internal::Base -base;

use Sentry::Envelope::Item                   ();
use Sentry::Internal::AtExit                 ();
use Sentry::Internal::Logger                 qw(logger);
use Sentry::Internal::Runtime                ();
use Sentry::Internal::ReleaseHealth::Session qw(APPLICATION CRASHED);

# The release health sessions of a client, see
# https://develop.sentry.dev/sdk/telemetry/sessions/. Ended sessions wait
# in the client's sessions buffer.

# The client's options (read-only) and Sentry::Internal::Client::Buffers
has options => sub { die 'options is required' };
has buffers => undef;

has _application_session => undef;

# Set when the client closes: sessions end with it
has _closed => !!0;

sub close ($self) {
  $self->_closed(!!1);
  return;
}

# A session on $scope, the isolation scope of the program (mode
# application) or a request (mode request). Sessions belong to a release:
# undef without one, and once closed.
sub start_session ($self, $scope, $mode = APPLICATION) {
  my $options = $self->options;
  return undef if $self->_closed || !defined $options->{release};

  my $session = Sentry::Internal::ReleaseHealth::Session->start(
    mode        => $mode,
    release     => $options->{release},
    environment => $options->{environment},
    user        => $scope->user,
  );
  if ($mode eq APPLICATION) {
    $self->end_application_session;
    $self->_application_session($session);
  }
  $scope->session($session);
  return $session;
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
    && defined $options->{release}
    && $session->release eq $options->{release}
    && $session->environment eq $options->{environment}) {
    $previous->_application_session(undef);
    $self->_application_session($session);
    $scope->session($session);
    return $session;
  }

  $scope->session(undef);
  return $self->start_session($scope);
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
# record_event. A crash ends the session. Returns the session item to send
# in the envelope of the event (none for requests, which are counted): the
# crash must arrive with it, also if the process ending loses what follows.
sub record_event ($self, $scope, $event, %how) {
  my $session = $scope && $scope->session;
  return if !$session || $session->is_ended;
  return if $session->record_event($event, %how)->status ne CRASHED;

  $session->end;
  if ($session->mode ne APPLICATION) {
    $self->capture_session($session);
    return;
  }
  return if !$self->_may_send($session);
  return Sentry::Envelope::Item->new(
    type    => 'session',
    payload => $session->to_payload
  );
}

# Ended sessions wait to be sent with others, at most a minute
sub capture_session ($self, $session) {
  return if !$self->_may_send($session);

  # After the flush at exit, e.g. a request a FastCGI loop left unfinished,
  # which an END block running after the one of Sentry::SDK ends. During
  # the exit steps, the flush follows within shutdown_timeout.
  $self->buffers->add(
    sessions => $session,
    ${^GLOBAL_PHASE} eq 'END' && !Sentry::Internal::AtExit::is_exiting()
  );
  return;
}

sub _may_send ($self, $session) {
  return !!0 if $self->_closed || !$session->belongs_to_this_process;

  # A program serving requests has no session of its own, see
  # https://develop.sentry.dev/sdk/telemetry/sessions/#server-model
  if ($session->mode eq APPLICATION
    && Sentry::Internal::Runtime->is_web_application) {
    logger->log('Not sending the session of a web application');
    return !!0;
  }
  return !!1;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::ReleaseHealth - Internal: the sessions of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs the
session methods of L<Sentry::Client> (C<start_session>,
C<continue_application_session>, C<end_session>,
C<end_application_session>, C<capture_session>) and the session update of
its event pipeline (C<record_event>): the session of the
program, one per client, and those of requests, sent through the client's
C<sessions> buffer (see L<Sentry::Internal::Client::Buffers>). C<close> stops it
from starting or sending sessions once the client is closed.

=cut
