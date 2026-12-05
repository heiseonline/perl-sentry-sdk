package Sentry::Client::ReleaseHealth;
use Sentry::Base 'Sentry::Client::Part';

use Sentry::Logger  qw(logger);
use Sentry::Runtime ();
use Sentry::Session qw(APPLICATION);

# The release health sessions of a client, see
# https://develop.sentry.dev/sdk/telemetry/sessions/. Like sentry-python's
# SessionFlusher, ended sessions wait in the client's sessions buffer.

has _application_session => undef;

# A session on $scope, the isolation scope of the program (mode
# application) or a request (mode request). Sessions belong to a release:
# undef without one, and from a closed client: sessions end with it.
sub start_session ($self, $scope, $mode = APPLICATION) {
  my $client  = $self->client;
  my $options = $client->get_options;
  return undef if !$client->is_active || !defined $options->{release};

  my $session = Sentry::Session->start(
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
  my $session = $previous && $previous->_application_session;
  my $options = $self->client->get_options;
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

sub end_session ($self, $session, $status = undef) {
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

# Ended sessions wait to be sent with others, at most a minute
sub capture_session ($self, $session) {
  my $client = $self->client;
  return if !$client->is_active || !$session->belongs_to_this_process;

  # A program serving requests has no session of its own, see
  # https://develop.sentry.dev/sdk/telemetry/sessions/#server-mode
  return logger->log('Not sending the session of a web application')
    if $session->mode eq APPLICATION && Sentry::Runtime->is_web_application;

  # At exit, e.g. a request a FastCGI loop left unfinished, which an END
  # block running after the flush of Sentry::SDK ends
  $client->buffers->add(sessions => $session, ${^GLOBAL_PHASE} eq 'END');
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Client::ReleaseHealth - Internal: the sessions of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs the
session methods of L<Sentry::Client> (C<start_session>,
C<continue_application_session>, C<end_session>,
C<end_application_session>, C<capture_session>): the session of the
program, one per client, and those of requests, sent through the client's
C<sessions> buffer (see L<Sentry::Client::Buffers>).

=cut
