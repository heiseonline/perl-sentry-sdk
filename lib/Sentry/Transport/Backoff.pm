package Sentry::Transport::Backoff;
use Mojo::Base -base, -signatures;

use List::Util qw(min);
use Readonly   qw(Readonly);
use Time::HiRes;

Readonly my $MAX_DELAY => 300;

has _failures => 0;
has _until    => 0;

sub is_suspended ($self, $now = Time::HiRes::time) {
  return $self->_until > $now;
}

# Returns the delay in seconds, or undef if the failure was not counted:
# requests sent in parallel fail together, which must count as one failure
# instead of jumping to the maximum delay.
sub failure ($self, $now = Time::HiRes::time) {
  return undef if $self->is_suspended($now);

  my $failures = $self->_failures + 1;
  my $delay    = min 2**$failures, $MAX_DELAY;
  $self->_failures($failures)->_until($now + $delay);

  return $delay;
}

sub success ($self) {
  $self->_failures(0);
  return;
}

1;
