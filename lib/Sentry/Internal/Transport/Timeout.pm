package Sentry::Internal::Transport::Timeout;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type qw(instance_of);
use List::Util             qw(max);

# A timeout that shrinks as time passes, for HTTP::Tiny: its timeout limits
# each step (connect, TLS handshake, every read and write) on its own, so a
# server sending a byte now and then could hold the application for good.
# Passed as timeout, this object is read as the seconds left whenever
# HTTP::Tiny, IO::Socket::IP or IO::Socket::SSL wait, which bounds the
# request as a whole. Name resolution is not bounded by any timeout.

use overload
  '0+'     => \&seconds_left,
  'bool'   => sub {1},
  '""'     => \&seconds_left,
  fallback => 1;

# Never 0: for IO::Socket::SSL and HTTP::Tiny that means no timeout at all
use constant _MINIMUM => 0.001;

has deadline =>
  (required => 1, isa => instance_of('Sentry::Internal::Deadline'));

sub seconds_left ($self, @) {
  return max _MINIMUM, $self->deadline->remaining;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Timeout - Internal: a timeout for a request as a whole

=head1 DESCRIPTION

Internal. Numifies to the seconds left until its L<Sentry::Internal::Deadline>
C<deadline> (at least a millisecond).

=cut
