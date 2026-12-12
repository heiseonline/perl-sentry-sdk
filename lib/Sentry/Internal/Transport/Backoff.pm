package Sentry::Internal::Transport::Backoff;
use Sentry::Internal::Base -base;

use List::Util              qw(min);
use Sentry::Internal::Clock ();

# Consecutive network errors (see Sentry::Internal::Transport::Protocol). A single one
# may be a hiccup; from the second on, sending is suspended with growing
# delays, so that an unreachable Sentry costs the application the timeout of
# one request now and then, not of every event, and refused or reset
# connections do not let envelopes pile up in the background. Timeouts in
# an event loop do not count (see Sentry::Internal::Transport::Delivery::Mojo). Measured with the monotonic
# clock: setting the system's time must not end or prolong it.

use constant _MAX_DELAY          => 300;
use constant _TOLERATED_FAILURES => 1;

has _failures => (is => 'rw', default => 0);
has _until    => (is => 'rw', default => 0);

# In a row
sub failures ($self) {
  return $self->_failures;
}

sub is_suspended ($self) {
  return $self->_until > Sentry::Internal::Clock::monotonic();
}

# By the monotonic clock; in the past while sending goes on
sub suspended_until ($self) {
  return $self->_until;
}

# Returns the delay in seconds, or undef if sending goes on
sub failure ($self) {
  return undef if $self->is_suspended;

  my $failures = $self->_failures + 1;
  $self->_failures($failures);
  return undef if $failures <= _TOLERATED_FAILURES;

  my $delay = min 2**($failures - _TOLERATED_FAILURES), _MAX_DELAY;
  $self->_until(Sentry::Internal::Clock::monotonic() + $delay);
  return $delay;
}

sub success ($self) {
  $self->_failures(0);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Backoff - Internal: suspends sending after repeated network errors

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Counts
consecutive network errors and suspends
sending from the second one on, for 2 seconds, doubling up to 5 minutes,
until a request succeeds. See L<Sentry::SDK/"SENDING">.

=cut
