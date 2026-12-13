package Sentry::Internal::Transport::Route::HeldQueue;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Route';

use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::Transport::ClientReports qw(QUEUE_OVERFLOW);
use Sentry::Internal::Transport::Protocol      ();
use Sentry::Internal::Transport::Route::Offer  qw(TAKEN);
use Sentry::Internal::Type                     qw(POSITIVE_INTEGER);

# Held back while a request runs, or once the time a flush gave is up:
# they wait for the end of the request or the next flush (see
# Sentry::Internal::Transport::Queue), which sends them with the routes
# that held them back.

# The option transport_queue_size
has queue_size => (required => 1, isa => POSITIVE_INTEGER);

sub _queue () {
  require Sentry::Internal::Transport::Queue;
  return 'Sentry::Internal::Transport::Queue';
}

sub is_open ($self, $routes) {
  my $send_by = $routes->send_by;
  return _queue()->is_held || !!($send_by && $send_by->has_passed);
}

sub offer ($self, $envelope, $routes) {
  return TAKEN if _queue()->add($routes, $envelope, $self->queue_size);
  logger->warn(
    'Too many envelopes held back, dropping '
      . Sentry::Internal::Transport::Protocol->describe($envelope),
    __PACKAGE__
  );
  $self->protocol->record_lost(QUEUE_OVERFLOW, $envelope);
  return TAKEN;
}

sub waiting ($self) {
  return 'held back';
}

# Of all routes of the process: the queue is one
sub waiting_logs ($self) {
  return _queue()->logs;
}

# Sends what is held back, see Sentry::Internal::Transport::Queue's drain
sub drain ($self, $deadline) {
  return _queue()->drain($deadline);
}

# Whether it holds back anything, also of other transports
sub holds_any ($self) {
  return !!_queue()->size;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Route::HeldQueue - Internal: holds envelopes back until a request has ended

=head1 DESCRIPTION

Internal, see C<Sentry::Internal::Transport::Routes>.

=cut
