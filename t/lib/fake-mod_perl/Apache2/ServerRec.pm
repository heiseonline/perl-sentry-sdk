package Apache2::ServerRec;
use Sentry::Internal::Base -base;

has handlers   => (is      => 'lazy', default => sub { {} });
has next       => (is      => 'rw');
has is_virtual => (default => 0);
# PerlOptions, e.g. { Parent => 1 }
has options => (is => 'lazy', default => sub { {} });

sub push_handlers ($self, $phase, $handler) {
  push $self->handlers->{$phase}->@*, $handler;
  return 1;
}

sub get_handlers ($self, $phase) {
  return $self->handlers->{$phase};
}

sub is_perl_option_enabled ($self, $option) {
  return !!$self->options->{$option};
}

1;
