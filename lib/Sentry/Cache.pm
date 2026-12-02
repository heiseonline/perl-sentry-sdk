package Sentry::Cache;
use Mojo::Base -base, -signatures;

# The cache lives as long as the process. Without a limit, a long-running
# worker would keep the source of every file that ever appeared in a stack
# trace.
has max_entries => 100;
has _cache      => sub { {} };
has _keys       => sub { [] };

my $Instance;

sub get_instance ($package) {
  $Instance //= $package->new;
  return $Instance;
}

sub set ($self, $key, $value) {
  if (!exists $self->_cache->{$key}) {
    push $self->_keys->@*, $key;
    delete $self->_cache->{ shift $self->_keys->@* }
      while $self->_keys->@* > $self->max_entries;
  }

  $self->_cache->{$key} = $value;
}

sub get ($self, $key) {
  return $self->_cache->{$key};
}

# `has` is taken by Mojo::Base, so we have to use a different name
sub exists ($self, $key) {
  return exists $self->_cache->{$key};
}

1;
