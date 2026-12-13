package Mock::Sentry::Client;
use Sentry::Internal::Base -base;

use Scalar::Util ();
use Sentry::Internal::Client::Core::NoOp ();
use Sentry::Internal::Client::Cores ();
use Sentry::Options ();

# Records nothing, as the core of a client that is off, but under the
# mock's options
{
  package Mock::Sentry::Client::Core;
  use Sentry::Internal::Base 'Sentry::Internal::Client::Core::NoOp';

  has client => (required => 1);

  sub new($class, %args) {
    my $self = $class->SUPER::new(%args);
    Scalar::Util::weaken($self->{client});
    return $self;
  }

  sub is_active($self) {
    $self->client->is_active;
  }

  sub get_options($self) {
    $self->client->get_options;
  }

  sub is_tracing_enabled($self) {
    $self->get_options->is_tracing_enabled;
  }
}

sub new($class, @args) {
  my $self = $class->SUPER::new(@args);
  Sentry::Internal::Client::Cores->register(
    $self,
    Mock::Sentry::Client::Core->new(client => $self),
  );
  return $self;
}

has [qw(last_captured)] => (is => 'rw');

# The events of capture_event, oldest first
has captured_events => (is => 'lazy', default => sub { [] });

# What the capture methods return, i.e. undef simulates a dropped event
has event_id => (is => 'rw', default => 'mock-event-id');

sub is_active($self) {
  1;
}

has options => (is => 'lazy', default => sub { { max_breadcrumbs => 100 } });

# As a client has them: validated, read through accessors
has _options => (
  is => 'lazy',
  default => sub ($self) { Sentry::Options->new($self->options) },
);
sub get_options($self) {
  return $self->_options;
}

# Asked by the SDK's own Carp wrappers, e.g. when a module of the test
# croaks inside an eval: none installed
sub get_integration($self, $class) {
  undef;
}

sub capture_message(
  $self,
  $message,
  $level = undef,
  $hint = undef,
  $scope = undef,
) {
  $self->last_captured({
    message => $message,
    level => $level,
    hint => $hint,
    scope => $scope,
  });
  return $self->event_id;
}

sub capture_event($self, $event, $hint = undef, $scope = undef) {
  push $self->captured_events->@*, $event;
  $self->last_captured({ event => $event, hint => $hint, scope => $scope });
  return $self->event_id;
}

sub capture_exception($self, $exception, $hint = undef, $scope = undef) {
  $self->last_captured({
    exception => $exception,
    hint => $hint,
    scope => $scope,
  });
  return $self->event_id;
}

1;
