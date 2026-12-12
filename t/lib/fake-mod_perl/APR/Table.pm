package APR::Table;
use Sentry::Internal::Base -base;

# Pairs in order; names are case-insensitive, repeated names allowed
has pairs => (is => 'rw', default => sub { [] });

# Like the real one: all values in list context, none if there are none
sub get ($self, $name) {
  my @values = map { $_->[1] } grep { lc $_->[0] eq lc $name } $self->pairs->@*;
  return wantarray ? @values : $values[0];
}

sub set ($self, $name, $value) {
  $self->pairs([
    (grep { lc $_->[0] ne lc $name } $self->pairs->@*), [$name, $value]
  ]);
  return;
}

sub do ($self, $cb) {    ## no critic (Subroutines::ProhibitBuiltinHomonyms)
  for my $pair ($self->pairs->@*) {
    last if !$cb->($pair->@*);
  }
  return;
}

1;
