package Sentry::Internal::Transport::Route::Inline;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Route';

use Sentry::Internal::Deadline                ();
use Sentry::Internal::Transport::Route::Offer qw(TAKEN);

# Posted while the caller waits: the last route, which takes everything

sub offer ($self, $envelope, $routes) {
  $self->post($envelope, $routes);
  return TAKEN;
}

sub posts ($self) {
  return !!1;
}

# Ends by $deadline and by the one the routes send by, if given
sub post ($self, $envelope, $routes, $deadline = undef) {
  $self->protocol->send($envelope,
    Sentry::Internal::Deadline->earliest($deadline, $routes->send_by));
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Route::Inline - Internal: sends while the caller waits

=head1 DESCRIPTION

Internal, see C<Sentry::Internal::Transport::Routes>.

=cut
