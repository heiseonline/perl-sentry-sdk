package Apache2::ServerUtil;
use Sentry::Base -base;

has handlers => sub { {} };

sub server ($class) {
  state $server = $class->new;
  return $server;
}

sub push_handlers ($self, $phase, $handler) {
  push $self->handlers->{$phase}->@*, $handler;
  return 1;
}

1;
