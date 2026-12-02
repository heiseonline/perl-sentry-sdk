package Mock::Sentry::Client;
use Mojo::Base -base, -signatures;

has [qw(_captured_message)];

# The events of capture_event, oldest first
has captured_events => sub { [] };

# What the capture methods return, i.e. undef simulates a dropped event
has event_id => 'mock-event-id';

sub is_active ($self) {1}

sub get_options ($self) { return { max_breadcrumbs => 100 } }

sub capture_message (
  $self, $message,
  $level = undef,
  $hint  = undef,
  $scope = undef
) {
  $self->_captured_message(
    { message => $message, level => $level, hint => $hint, scope => $scope });
  return $self->event_id;
}

sub capture_event ($self, $event, $hint = undef, $scope = undef) {
  push $self->captured_events->@*, $event;
  $self->_captured_message({ event => $event, hint => $hint, scope => $scope });
  return $self->event_id;
}

sub capture_exception ($self, $exception, $hint = undef, $scope = undef) {
  $self->_captured_message({
    exception => $exception, hint => $hint, scope => $scope });
  return $self->event_id;
}

1;
