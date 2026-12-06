package Apache2::ServerRec;
use Sentry::Internal::Base -base;

has handlers   => sub { {} };
has next       => undef;
has is_virtual => 0;
has options    => sub { {} };    # PerlOptions, e.g. { Parent => 1 }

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
