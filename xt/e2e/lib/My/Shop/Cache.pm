# Cache::Memcached as applications often wrap it: a namespace per
# application and a get_or_create that computes and stores what is missing.
package My::Shop::Cache;

use strict;
use warnings;
use parent 'Cache::Memcached';

sub new {
  my ($class, $namespace) = @_;
  return $class->SUPER::new({
    servers => ['memcached:11211'],
    namespace => "$namespace:",
  });
}

sub get_or_create {
  my ($self, $key, $expires, $create) = @_;
  my $value = $self->get($key);
  return $value if defined $value;
  $value = $create->();
  $self->set($key, $value, $expires);
  return $value;
}

1;
