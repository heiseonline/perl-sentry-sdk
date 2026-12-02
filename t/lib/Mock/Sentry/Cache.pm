package Mock::Sentry::Cache;
use Sentry::Base 'Sentry::Cache';

has set_calls => sub { [] };

sub set ($self, $key, $value, $size = 0) {
  push $self->set_calls->@*, [$key, $value];
  return $self->SUPER::set($key, $value, $size);
}

1;
