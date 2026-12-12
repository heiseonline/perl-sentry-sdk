package Mock::Sentry::Client;
use Sentry::Internal::Base -base;

use Sentry::Options ();

has [qw(last_captured)] => (is => 'rw');

# The events of capture_event, oldest first
has captured_events => (is => 'lazy', default => sub { [] });

# What the capture methods return, i.e. undef simulates a dropped event
has event_id => (is => 'rw', default => 'mock-event-id');

sub is_active ($self) {1}

sub before_start_root_span ($self) {return}

has options => (is => 'lazy', default => sub { { max_breadcrumbs => 100 } });

# The arguments of record_lost_event calls
has lost_events => (is => 'lazy', default => sub { [] });

# As a client has them: validated, read through accessors
has _options => (
  is      => 'lazy',
  default => sub ($self) { Sentry::Options->new($self->options) }
);
sub get_options ($self) { return $self->_options }

sub is_tracing_enabled ($self) {
  return defined $self->options->{traces_sample_rate};
}

sub org_id ($self) {undef}

# Asked by the SDK's own die handler and Carp wrappers, e.g. when a module
# of the test croaks inside an eval: none installed, no variables captured
sub get_integration ($self, $class) {undef}
sub local_variables ($self)         {undef}

# Only the values of the trace, as strings
sub dynamic_sampling_context ($self, %trace) {
  return { map { defined $trace{$_} ? ($_ => "$trace{$_}") : () } keys %trace };
}

sub record_lost_event ($self, @args) {
  push $self->lost_events->@*, [@args];
  return;
}

sub capture_message (
  $self, $message,
  $level = undef,
  $hint  = undef,
  $scope = undef
) {
  $self->last_captured(
    { message => $message, level => $level, hint => $hint, scope => $scope });
  return $self->event_id;
}

sub capture_event ($self, $event, $hint = undef, $scope = undef) {
  push $self->captured_events->@*, $event;
  $self->last_captured({ event => $event, hint => $hint, scope => $scope });
  return $self->event_id;
}

sub capture_exception ($self, $exception, $hint = undef, $scope = undef) {
  $self->last_captured({
    exception => $exception, hint => $hint, scope => $scope });
  return $self->event_id;
}

1;
