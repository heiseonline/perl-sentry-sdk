package Sentry::Cache;
use Mojo::Base -base, -signatures;

# The cache lives as long as the process. Without a limit, a long-running
# worker would keep the source of every file that ever appeared in a stack
# trace. max_size bounds the sum of the sizes given to set().
has max_entries => 100;
has max_size    => 10_000_000;
has _cache      => sub { {} };
has _keys       => sub { [] };
has _sizes      => sub { {} };
has _size       => 0;

my $Instance;

sub get_instance ($package) {
  $Instance //= $package->new;
  return $Instance;
}

# Entries are evicted in the order they were first set. The entry just set
# stays, even if it alone exceeds max_size.
sub set ($self, $key, $value, $size = 0) {
  my $keys = $self->_keys;
  push $keys->@*, $key if !exists $self->_cache->{$key};
  $self->_cache->{$key} = $value;
  $self->_size($self->_size - ($self->_sizes->{$key} // 0) + $size);
  $self->_sizes->{$key} = $size;

  while ($keys->@* > 1
    && ($keys->@* > $self->max_entries || $self->_size > $self->max_size)) {
    my $index    = $keys->[0] eq $key ? 1 : 0;
    my ($oldest) = splice $keys->@*, $index, 1;
    delete $self->_cache->{$oldest};
    $self->_size($self->_size - delete $self->_sizes->{$oldest});
  }

  return;
}

sub get ($self, $key) {
  return $self->_cache->{$key};
}

# `has` is taken by Mojo::Base, so we have to use a different name
sub exists ($self, $key) {
  return exists $self->_cache->{$key};
}

1;
