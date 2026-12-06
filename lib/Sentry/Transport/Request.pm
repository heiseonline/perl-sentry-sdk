package Sentry::Transport::Request;
use Sentry::Base -base;

use Sentry::Deadline ();

# An envelope ready to be posted, for the HTTP client sending it
has url     => sub { die 'url is required' };
has headers => sub { {} };
has body    => sub { die 'body is required' };

# Sentry::Envelope; what is lost if the request fails
has envelope => sub { die 'envelope is required' };

# For log messages, e.g. the event id
has description => '';

# Called with a Sentry::Transport::Response and the request
has on_response => sub { die 'on_response is required' };

# A Sentry::Deadline the request must be done by, if earlier than the
# delivery's timeout allows (flush)
has deadline => undef;

# A Sentry::Transport::Retry if a failure without response may be retried
has retry => undef;

# For the deliveries: seconds to pause before sending again after
# $response, undef if it is the last. $waited: whether the application
# waits for the request.
sub retry_pause ($self, $response, $waited) {
  my $retry = $self->retry // return undef;
  return $retry->pause_after($response, $waited);
}

# For the deliveries: the Sentry::Deadline an attempt must be done by, given
# the seconds the delivery allows a request
sub attempt_deadline ($self, $timeout) {
  return Sentry::Deadline->earliest(Sentry::Deadline->after($timeout),
    $self->deadline, $self->retry ? $self->retry->deadline : ());
}

# For the deliveries: called once per request
sub respond ($self, $response) {
  $self->on_response->($response, $self);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Request - Internal: an envelope ready to be posted

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::Transport::Protocol> makes of an envelope for the deliveries
(L<Sentry::Transport::Delivery>) to post: URL, headers and body, the
L<Sentry::Deadline> it must be done by, its L<Sentry::Transport::Retry>,
and the callback that gets its L<Sentry::Transport::Response>.

=cut
