package Sentry::Internal::Transport::Route::EventLoop;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Route';

use Sentry::Internal::Transport::Route::Offer qw(TAKEN);
use Sentry::Internal::Type                    qw(instance_of);

# Posted in the background of a running Mojo::IOLoop. Nobody waits for it:
# it is neither held back nor bound to the deadline of a flush.

has delivery =>
  (required => 1, isa => instance_of('Sentry::Internal::Transport::Delivery'));

sub is_open ($self, $routes) {
  return $self->delivery->is_usable;
}

sub offer ($self, $envelope, $routes) {
  $self->post($envelope, $routes);
  return TAKEN;
}

sub posts ($self) {
  return !!1;
}

sub post ($self, $envelope, $routes, $deadline = undef) {
  $self->protocol->send($envelope, $deadline);
  return;
}

sub is_healthy ($self) {
  return !$self->delivery->is_full;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Route::EventLoop - Internal: sends in the background of Mojo::IOLoop

=head1 DESCRIPTION

Internal, see C<Sentry::Internal::Transport::Routes>.

=cut
