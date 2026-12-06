package Sentry::Transport::Retry;
use Sentry::Base -base;

use Errno        ();
use Sentry::Util ();

# Whether and when a request that failed without response is sent again. A
# refused or reset connection, e.g. while Sentry or a proxy restarts or when
# Sentry closed a kept connection meanwhile, is often gone a moment later.
# What Sentry answered is final: 429 and 413 must not be retried, other
# errors would fail again. Retries start and end by the deadline, so the
# worst case stays what the first attempt alone may take.

# Before the second and the third attempt. Where the application waits for
# the request, only the short one: during an outage every event of a CGI
# process would cost the long pause as well, as no backoff outlives it.
use constant { _WAITED => [0.2], _BACKGROUND => [0.2, 1], };

# Varied by up to a quarter, so that the workers of a server do not come
# back all at once
use constant _JITTER => 0.25;

# Left for an attempt after the pause: one with less would only time out,
# hiding the error that made it retry
use constant _MIN_ATTEMPT => 0.25;

has deadline => sub { die 'deadline is required' };    # Sentry::Deadline
has _pauses  => sub { die '_pauses is required' };
has _retries => 0;

sub waited ($class, $deadline) {
  return $class->new(deadline => $deadline, _pauses => _WAITED);
}

sub in_background ($class, $deadline) {
  return $class->new(deadline => $deadline, _pauses => _BACKGROUND);
}

# Seconds to pause before sending again after $response, undef if it is
# the last
sub pause_after ($self, $response) {
  return undef if !$response->is_transient;
  my $pause = $self->_pauses->[$self->_retries] // return undef;
  $pause *= 1 + _JITTER * (2 * Sentry::Util::random() - 1);
  return undef if $pause + _MIN_ATTEMPT > $self->deadline->remaining;
  $self->_retries($self->_retries + 1);
  return $pause;
}

# The texts of $! that a socket fails with for a while. Not those of name
# resolution: unbounded by any timeout, a lookup that failed slowly could
# fail slowly again.
my %Socket_errors
  = map { (_errno_text($_->()) => 1) }
  grep  {defined}
  map   { Errno->can($_) }
  qw(ECONNREFUSED ECONNRESET ECONNABORTED EHOSTUNREACH ENETUNREACH),
  qw(ENETDOWN ETIMEDOUT EPIPE);

sub _errno_text ($number) {
  local $! = $number;
  return "$!";
}

# For the senders, which get the errors of connecting as text
sub is_socket_error ($class, $error) {
  return !!(defined $error && $Socket_errors{$error});
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Retry - Internal: retries of a request that failed without response

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Transport::Request> that failed without response for a reason
that may be gone a moment later (see
L<Sentry::Transport::Response/"is_transient">) is sent again: once after
about 0.2 seconds where the application waits for it, also a second time
after about 1 second in the background (sender process, L<Mojo::IOLoop>),
as long as a quarter of a second is left for the attempt before
C<deadline>, a L<Sentry::Deadline>. See L<Sentry::SDK/"SENDING">.

=head1 METHODS

=head2 waited, in_background

  my $retry = Sentry::Transport::Retry->waited($deadline);

The retries of a request the application waits for, or not.

=head2 pause_after

  my $pause = $retry->pause_after($response);

Seconds to pause before sending the request again after the
L<Sentry::Transport::Response>, or C<undef> if it is the last one.

=head2 is_socket_error

  my $transient = Sentry::Transport::Retry->is_socket_error($error);

Whether the text is that of an error of a socket that may be gone a moment
later (refused, reset, unreachable, timed out), for the senders.

=cut
