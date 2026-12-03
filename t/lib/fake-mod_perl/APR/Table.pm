package APR::Table;
use Sentry::Base -base;

# Pairs in order; names are case-insensitive, repeated names allowed
has pairs => sub { [] };

sub get ($self, $name) {
  my ($pair) = grep { lc $_->[0] eq lc $name } $self->pairs->@*;
  return $pair ? $pair->[1] : undef;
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
