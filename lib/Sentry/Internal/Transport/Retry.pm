package Sentry::Internal::Transport::Retry;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type     qw(POSITIVE_NUMBER);
use Errno                      ();
use Sentry::Internal::Deadline ();
use Sentry::Internal::Random   ();

# Whether and when a request that failed without response is sent again. A
# refused or reset connection, e.g. while Sentry or a proxy restarts or when
# Sentry closed a kept connection meanwhile, is often gone a moment later.
# What Sentry answered is final: the spec has every response discarded
# (foundations/client-reports/#how-to-handle-failed-requests), 5xx included.
#
# Where no application waits (sender process, Mojo::IOLoop), pauses double
# from 0.2 seconds as long as the attempts end within half a minute of the
# first: an envelope outlives a restart of Sentry or its proxy, while a
# longer outage still loses it rather than piling up envelopes. Where the
# application waits, there is one pause only, and all attempts stay
# within the timeout the first one alone may take: during an outage every
# event of a CGI process would cost more, as no backoff outlives it.

use constant _FIRST_PAUSE       => 0.2;
use constant _WAITED_RETRIES    => 1;
use constant _BACKGROUND_BUDGET => 30;

# Varied by up to a quarter, so that the workers of a server do not come
# back all at once
use constant _JITTER => 0.25;

# Left for an attempt after the pause: one with less would only time out,
# hiding the error that made it retry. Also for the deliveries.
use constant MIN_ATTEMPT => 0.25;

# Seconds all attempts may take where the application waits (http_timeout)
has timeout => (required => 1, isa => POSITIVE_NUMBER);

# Whether sending may go on at all, asked before each retry: Sentry may
# have become unreachable or rate limited the envelope meanwhile, as other
# requests learned (see Sentry::Internal::Transport::Protocol)
has allows => (
  is      => 'lazy',
  default => sub {
    sub () { !!1 }
  }
);

# A Sentry::Internal::Deadline: the first attempt
has _started => (is => 'rw');
has _retries => (is => 'rw', default => 0);

sub new ($class, @args) {
  return $class->SUPER::new(@args)
    ->_started(Sentry::Internal::Deadline->after(0));
}

# The Sentry::Internal::Deadline all attempts end by. $waited: whether the
# application waits for the request, which the delivery posting it knows.
sub deadline ($self, $waited) {
  return $self->_started->extended_by(
    $waited ? $self->timeout : _BACKGROUND_BUDGET);
}

# Seconds to pause before sending again after $response, undef if it is
# the last. $deadline: the request's (flush, shutdown_timeout), if any.
sub pause_after ($self, $response, $waited, $deadline = undef) {
  return undef if !$response->is_transient;
  my $retries = $self->_retries;
  return undef if $waited && $retries >= _WAITED_RETRIES;

  my $pause = _FIRST_PAUSE * 2**$retries;
  $pause *= 1 + _JITTER * (2 * Sentry::Internal::Random::random() - 1);
  my $remaining
    = Sentry::Internal::Deadline->earliest($self->deadline($waited), $deadline)
    ->remaining;
  return undef if $pause + MIN_ATTEMPT > $remaining || !$self->allows->();
  $self->_retries($retries + 1);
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

# For the deliveries, which get the errors of connecting as text
sub is_socket_error ($class, $error) {
  return !!(defined $error && $Socket_errors{$error});
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Retry - Internal: retries of a request that failed without response

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Internal::Transport::Request> that failed without response for a reason
that may be gone a moment later (see
L<Sentry::Internal::Transport::Response/"is_transient">) is sent again. Where
the application does not wait for it (sender process, L<Mojo::IOLoop>),
after pauses doubling from about 0.2 seconds, as long as the attempts end
within 30 seconds of the first one. Where it waits, once after about 0.2
seconds, all attempts within C<timeout>. Either way only with a quarter of a
second left for the attempt, also before the deadline of the request. See
L<Sentry::SDK/"SENDING">.

=head1 METHODS

=head2 new

  my $retry = Sentry::Internal::Transport::Retry->new(timeout => $http_timeout);

The retries of one request, whose first attempt starts now.

=head2 deadline

  my $deadline = $retry->deadline($waited);

The L<Sentry::Internal::Deadline> all attempts end by: C<timeout> after the
first one where the application waits, 30 seconds after it where not.

=head2 pause_after

  my $pause = $retry->pause_after($response, $waited, $deadline);

Seconds to pause before sending the request again after the
L<Sentry::Internal::Transport::Response>, or C<undef> if it is the last one.
C<$waited>: whether the application waits for the request; the delivery
posting it knows (see L<Sentry::Internal::Transport::Delivery/"waited">).
C<$deadline>: the request's, if it has one.

=head2 is_socket_error

  my $transient = Sentry::Internal::Transport::Retry->is_socket_error($error);

Whether the text is that of an error of a socket that may be gone a moment
later (refused, reset, unreachable, timed out), for the deliveries.

=cut
