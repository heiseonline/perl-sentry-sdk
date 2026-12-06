package Sentry::Internal::Transport::Delivery;
use Sentry::Internal::Base -base;

# A way to post the requests of Sentry::Internal::Transport::Protocol, tied to one
# HTTP client. All deliveries keep the same contract, so that the protocol
# (rate limits, backoff, retries, client reports) is the same on each. The
# spec leaves the split to the SDK; this one follows createTransport and
# makeRequest of sentry-javascript.

# Whether the application waits for the requests it posts: the retries
# pause less where it does (see Sentry::Internal::Transport::Retry)
has waited => !!1;

# Whether it takes requests now. Never dies.
sub is_usable ($self) {
  return !!1;
}

# Returns true if it took the request: it then calls $request->respond
# exactly once, with a Sentry::Internal::Transport::Response, maybe before it returns.
# False if not: a usable delivery is full, one that failed meanwhile is no
# longer usable. Never dies; what fails becomes the response.
sub send ($self, $request) {
  die ref($self) . " does not implement send\n";
}

# Waits until the requests taken have their responses, until $deadline (a
# Sentry::Internal::Deadline). Returns whether they have.
sub flush ($self, $deadline) {
  return !!1;
}

# Whether as many requests are pending as it takes
sub is_full ($self) {
  return !!0;
}

# Closes the connections it keeps for the next request
sub disconnect ($self) {
  return;
}

# When (monotonic) the connection kept for the next request is due to be
# closed, if one is kept and closed by close_idle
sub closes_at ($self) {
  return undef;
}

sub close_idle ($self) {
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Delivery - Internal: the contract of the ways requests get to Sentry

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The base
class of the deliveries of L<Sentry::Transport::Http>: they post the
L<Sentry::Internal::Transport::Request>s that L<Sentry::Internal::Transport::Protocol> makes
and tell it the L<Sentry::Internal::Transport::Response>, nothing more, so that
the protocol of L<transport|https://develop.sentry.dev/sdk/foundations/transport/>
(rate limits, client reports, retries) is the same whichever posts.

L<Sentry::Internal::Transport::Delivery::HttpTiny> posts and waits for the response,
in every process; L<Sentry::Internal::Transport::Delivery::Mojo> posts in the
background of a running L<Mojo::IOLoop>. A delivery belongs to the process
that made it: a forked child must neither use nor close the connections of
its parent, and never gets the responses of the parent's requests.

=head1 ATTRIBUTES

=head2 waited

Whether the application waits for the requests posted: the retries of
those it does not wait for pause longer (see L<Sentry::Internal::Transport::Retry>).

=head1 METHODS

=head2 is_usable

Whether the delivery takes requests now. Never dies.

=head2 send

  my $taken = $delivery->send($request);

Posts the request and returns true; the request's C<respond> is then
called exactly once, maybe before C<send> returns. False if it did not
take the request: then it is full while still usable, or it failed
meanwhile and is no longer usable, so the next delivery may post it.
A request failing without response for a transient reason is posted
again as its L<Sentry::Internal::Transport::Retry> says, all attempts by the
request's deadline. Never dies: what fails is the response.

=head2 flush

  my $all_done = $delivery->flush($deadline);

Waits until the requests taken have their responses, by the
L<Sentry::Internal::Deadline>, and returns whether they have.

=head2 is_full

Whether as many requests are pending as the delivery takes.

=head2 disconnect

Closes the connection kept for the next request.

=head2 closes_at, close_idle

When the connection kept for the next request is due to be closed, by the
monotonic clock (L<Sentry::Internal::Clock/"monotonic">), or undef if none is kept;
C<close_idle> closes it once that time has come.

=cut
