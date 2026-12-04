package Sentry::Transport::Backoff;
use Sentry::Base -base;

use List::Util qw(min);
use Time::HiRes;

# Consecutive failures of requests the application waited for. A single one
# may be a hiccup; from the second on, sending is suspended with growing
# delays, so that an unreachable Sentry costs the application the timeout of
# one request now and then, not of every event.

use constant _MAX_DELAY          => 300;
use constant _TOLERATED_FAILURES => 1;

has _failures => 0;
has _until    => 0;

sub is_suspended ($self, $now = Time::HiRes::time) {
  return $self->_until > $now;
}

# Epoch; in the past while sending goes on
sub suspended_until ($self) {
  return $self->_until;
}

# Returns the delay in seconds, or undef if sending goes on
sub failure ($self, $now = Time::HiRes::time) {
  return undef if $self->is_suspended($now);

  my $failures = $self->_failures + 1;
  $self->_failures($failures);
  return undef if $failures <= _TOLERATED_FAILURES;

  my $delay = min 2**($failures - _TOLERATED_FAILURES), _MAX_DELAY;
  $self->_until($now + $delay);
  return $delay;
}

sub success ($self) {
  $self->_failures(0);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Backoff - Internal: suspends sending after repeated network errors

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Counts
consecutive failures of requests the application waited for and suspends
sending from the second one on, for 2 seconds, doubling up to 5 minutes,
until a request succeeds. See L<Sentry::SDK/"SENDING">.

=cut
