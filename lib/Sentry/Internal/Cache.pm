package Sentry::Internal::Cache;
use Sentry::Internal::Base -base;

# The cache lives as long as the process. Without a limit, a long-running
# worker would keep the source of every file that ever appeared in a stack
# trace. max_size bounds the sum of the sizes given to set().
has max_entries => (is => 'rw',   default => 100);
has max_size    => (is => 'rw',   default => 10_000_000);
has _cache      => (is => 'lazy', default => sub { {} });
has _keys       => (is => 'lazy', default => sub { [] });
has _sizes      => (is => 'lazy', default => sub { {} });
has _size       => (is => 'rw',   default => 0);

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

# `has` is the attribute declarator of Sentry::Internal::Base
sub exists ($self, $key) {
  return exists $self->_cache->{$key};
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Cache - Internal: a bounded cache for the life of the process

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The source
files read for the context lines of stack trace frames are kept here (see
L<Sentry::Internal::SourceFileRegistry>), up to C<max_entries> files and C<max_size>
bytes; the oldest entries are evicted first.
L<Sentry::SDK/"include_source_context"> is the public switch.

=cut
