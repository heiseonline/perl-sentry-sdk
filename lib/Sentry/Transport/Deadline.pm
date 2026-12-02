package Sentry::Transport::Deadline;
use Sentry::Base -base;

use List::Util qw(max);
use Time::HiRes;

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

has at => sub { die 'at is required' };    # epoch

sub in ($class, $seconds) {
  return $class->new(at => Time::HiRes::time + $seconds);
}

sub seconds_left ($self, @) {
  return max _MINIMUM, $self->at - Time::HiRes::time;
}

sub has_passed ($self) {
  return Time::HiRes::time >= $self->at;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Deadline - Internal: a timeout for a request as a whole

=head1 DESCRIPTION

Internal. Numifies to the seconds left until its epoch time C<at> (at least
a millisecond).

=cut
