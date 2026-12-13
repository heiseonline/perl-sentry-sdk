package Sentry::Internal::Transport::Route;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type qw(instance_of);

# One way an envelope takes to Sentry. Sentry::Internal::Transport::Routes
# offers each envelope to its routes in order; the first open one that
# takes it (see Sentry::Internal::Transport::Route::Offer) has sent, handed
# over, held back or dropped it. The last, Inline, takes everything.

has protocol => (
  required => true,
  isa => instance_of('Sentry::Internal::Transport::Protocol'),
);

# Whether it takes envelopes now. $routes: the routes asking.
sub is_open($self, $routes) {
  return true;
}

# TAKEN, or DECLINED for the next route to take it. Asked only while open.
sub offer($self, $envelope, $routes) {
  die ref($self) . " does not implement offer\n";
}

# Whether it posts the requests itself, i.e. sends without holding back or
# handing over (see post)
sub posts($self) {
  return false;
}

# For those that post: sends the envelope, the request ending by $deadline
# (a Sentry::Internal::Deadline) if given
sub post($self, $envelope, $routes, $deadline = undef) {
  die ref($self) . " does not post\n";
}

# How the logs it takes wait in this process, for the warning when there
# would be too many
sub waiting($self) {
  return 'pending';
}

# The logs it keeps waiting in this process
sub waiting_logs($self) {
  return 0;
}

sub aggregates_sessions($self) {
  return false;
}

# Spec: telemetry/traces/backpressure/#conditions
sub is_healthy($self) {
  return true;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Route - Internal: one way an envelope takes to Sentry

=head1 DESCRIPTION

Internal, see C<Sentry::Internal::Transport::Routes>.

=cut
