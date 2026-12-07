package Sentry::Internal::Transport::Request;
use Sentry::Internal::Base -base;

use Sentry::Internal::Deadline ();

# An envelope ready to be posted, for the HTTP client sending it
has url     => sub { die 'url is required' };
has headers => sub { {} };
has body    => sub { die 'body is required' };

# Sentry::Envelope; what is lost if the request fails
has envelope => sub { die 'envelope is required' };

# For log messages, e.g. the event id
has description => '';

# Called with a Sentry::Internal::Transport::Response and the request
has on_response => sub { die 'on_response is required' };

# A Sentry::Internal::Deadline the request must be done by, if earlier than the
# delivery's timeout allows (flush, shutdown_timeout)
has deadline => undef;

# A Sentry::Internal::Transport::Retry if a failure without response may be retried
has retry => undef;

# For the deliveries: seconds to pause before sending again after
# $response, undef if it is the last. $waited: whether the application
# waits for the request.
sub retry_pause ($self, $response, $waited) {
  my $retry = $self->retry // return undef;
  return $retry->pause_after($response, $waited, $self->deadline);
}

# For the deliveries: the Sentry::Internal::Deadline an attempt must be done
# by, given the seconds the delivery allows a request
sub attempt_deadline ($self, $timeout, $waited) {
  return Sentry::Internal::Deadline->earliest(
    Sentry::Internal::Deadline->after($timeout),
    $self->deadline, $self->retry ? $self->retry->deadline($waited) : ());
}

# For the deliveries, once the pause before a retry is over: whether it may
# still be sent (see Sentry::Internal::Transport::Retry's allows)
sub may_retry ($self) {
  my $retry = $self->retry // return !!0;
  return !!$retry->allows->();
}

# For the deliveries: the request is to be done by $deadline (a
# Sentry::Internal::Deadline or undef) as well, e.g. as the process exits
# meanwhile
sub shorten_to ($self, $deadline) {
  $self->deadline(
    Sentry::Internal::Deadline->earliest($self->deadline, $deadline));
  return $self;
}

# Whether its deadline passed: a failure then says nothing about Sentry
sub is_cut_short ($self) {
  my $deadline = $self->deadline;
  return !!($deadline && $deadline->has_passed);
}

# For the deliveries: called once per request
sub respond ($self, $response) {
  $self->on_response->($response, $self);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Request - Internal: an envelope ready to be posted

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::Internal::Transport::Protocol> makes of an envelope for the deliveries
(L<Sentry::Internal::Transport::Delivery>) to post: URL, headers and body, the
L<Sentry::Internal::Deadline> it must be done by, its L<Sentry::Internal::Transport::Retry>,
and the callback that gets its L<Sentry::Internal::Transport::Response>.

=cut
