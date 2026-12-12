package Sentry::Client;
use Sentry::Internal::Base -base;

use Sentry::Internal::Client::Core ();

# The public part of a client. Its state and work are those of its
# Sentry::Internal::Client::Core, which the SDK's own code finds by the
# client (see Sentry::Internal::Client::Cores): applications see no
# internal method.

# Arguments: those of Sentry::Internal::Client::Core
sub new ($class, %args) {
  my $self = $class->SUPER::new;
  $self->{_core} = Sentry::Internal::Client::Core->new(%args, client => $self);
  return $self;
}

sub is_active ($self) { $self->{_core}->is_active }

sub get_options ($self) { $self->{_core}->get_options }

# Called on every instrumented call
sub get_integration ($self, $class) {
  return $self->{_core}->get_integration($class);
}

sub flush ($self, $timeout = undef) { $self->{_core}->flush($timeout) }

sub close ($self, $timeout = undef) { $self->{_core}->close($timeout) }

sub capture_message ($self, @args) {
  return $self->{_core}->capture_message(@args);
}

sub capture_exception ($self, @args) {
  return $self->{_core}->capture_exception(@args);
}

sub capture_event ($self, @args) {
  return $self->{_core}->capture_event(@args);
}

sub capture_feedback ($self, @args) {
  return $self->{_core}->capture_feedback(@args);
}

sub capture_log ($self, @args) {
  return $self->{_core}->capture_log(@args);
}

sub capture_metric ($self, @args) {
  return $self->{_core}->capture_metric(@args);
}

sub capture_span ($self, @args) {
  return $self->{_core}->capture_span(@args);
}

sub capture_check_in ($self, @args) {
  return $self->{_core}->capture_check_in(@args);
}

sub capture_session ($self, @args) {
  return $self->{_core}->capture_session(@args);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Client - Turns captured data into events and hands them to the transport

=head1 SYNOPSIS

  my $client = Sentry::SDK->get_client;

  if (my $dbi = $client->get_integration('Sentry::Integration::DBI')) {
    ...
  }

  $client->flush(5) or warn 'not everything was sent to Sentry';

=head1 DESCRIPTION

L<Sentry::SDK/"init"> creates the client from the options and puts it on the
global scope; L<Sentry::SDK/"get_client"> returns it (before C<init>, and
without DSN and C<transport>, a L<Sentry::Client::NoOp> with the same
interface). The client applies the options (sampling, L<Sentry::SDK/"ignore_errors">,
L<Sentry::SDK/"before_send">, limits...) and the data of the scopes to an
event and passes it to its L<Sentry::Transport>, in the steps of
C<Sentry::Internal::Client::EventPipeline>.

Applications capture through L<Sentry::SDK>, which adds the data of the
scopes in effect; there is no need to create a client.

Its internal part, which the SDK's own modules use, is
C<Sentry::Internal::Client::Core>.

=head1 METHODS

=head2 is_active

False once the client is closed (see L</close>): it captures nothing then.
L<Sentry::Client::NoOp>, the client before L<Sentry::SDK/"init"> and
without DSN, is never active.

=head2 get_options

  my $release = $client->get_options->release;

The options the client uses, an immutable L<Sentry::Options>: validated,
with defaults and the C<SENTRY_*> environment variables applied.

=head2 get_integration

  my $integration = $client->get_integration('Sentry::Integration::DBI');

The instance of the given integration class the client uses, C<undef> if it
uses none. A default integration is used once the application loaded a
module it instruments.

=head2 flush

  my $all_sent = $client->flush($timeout);

Sends what is pending within C<$timeout> seconds (default:
L<Sentry::SDK/"shutdown_timeout">) and returns whether all of it was sent,
see L<Sentry::SDK/"flush">.

=head2 close

  my $all_sent = $client->close($timeout);

Like L</flush>, but the client captures nothing afterwards.

=head2 capture_message, capture_exception, capture_event

  my $event_id = $client->capture_message($message, $level, \%hint, $scope);
  my $event_id = $client->capture_exception($exception, \%hint, $scope);
  my $event_id = $client->capture_event(\%event, \%hint, $scope);

Capture with the data of C<$scope> only (none if not given) and return the
event id, or C<undef> if the event was not sent. Use the functions of
L<Sentry::SDK>, which pass the data of all scopes in effect. The message is
text or a L<Sentry::LogEntry>.

=head2 capture_feedback, capture_log, capture_metric, capture_span, capture_check_in, capture_session

Of L<Sentry::SDK/"capture_feedback">, L<Sentry::SDK/"logger">,
L<Sentry::SDK/"metrics">, a span that ended, L<Sentry::SDK/"capture_check_in">
and L<Sentry::SDK/"RELEASE HEALTH">, with the data of the scope given
only: use those, which pass the data of all scopes in effect.

=head1 INTERNAL METHODS

=head2 new

  my $client = Sentry::Client->new(options => \%options);

Used by L<Sentry::SDK/"init">; not part of the public API. Creates a
client from the options of L<Sentry::SDK/"init"> (a hash or a
L<Sentry::Options>), with its transport; dies if the transport cannot be
created.

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::Client::NoOp>, L<Sentry::Transport>

=cut
