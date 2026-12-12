package Sentry::Internal::Scope::Attributes;
use Sentry::Internal::Base -base;

use Scalar::Util                 qw(refaddr);
use Sentry::Internal::Attributes qw(is_reserved);
use Sentry::Internal::Normalizer ();

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/
# The attributes of a scope, for its logs, metrics and spans. Kept as given
# (a value, or a hash of value and unit) until the hooks of these have seen
# them; typed when sent (see Sentry::Internal::Attributes).

has _values => (is => 'lazy', default => sub { {} });

# Lists and hashes are copied: the caller may change its own. undef
# removes.
sub set ($self, $key, $value) {
  return $self->remove($key) if !defined $value;
  $self->_values->{$key} = _copied($value);
  return $self;
}

sub set_all ($self, $attributes) {
  $self->set($_ => $attributes->{$_}) for keys $attributes->%*;
  return $self;
}

sub remove ($self, $key) {
  delete $self->_values->{$key};
  return $self;
}

# Cycles broken and values limited as the normalizer does when the
# attributes are sent: a copy of a cycle would never end, one of shared
# references (a list holding the same list twice, each holding...) would
# grow exponentially
sub _copied ($value) {
  my $left = Sentry::Internal::Normalizer::MAX_EVENT_NODES;
  return _copy($value, {}, \$left);
}

sub _copy ($value, $ancestors, $left) {
  my $type          = ref $value;
  my $within_budget = $$left-- > 0;
  return $value if $type ne 'ARRAY' && $type ne 'HASH';
  my $address = refaddr $value;
  return Sentry::Internal::Normalizer::CIRCULAR if $ancestors->{$address};
  if (!$within_budget) {
    return $type eq 'ARRAY'
      ? Sentry::Internal::Normalizer::LEFT_OUT_ARRAY
      : Sentry::Internal::Normalizer::LEFT_OUT_HASH;
  }

  # Only ancestors make a cycle: siblings may share a reference
  local $ancestors->{$address} = 1;    ## no critic (Variables::ProhibitLocalVars)
  return [map { _copy($_, $ancestors, $left) } $value->@*] if $type eq 'ARRAY';
  return { map { ($_ => _copy($value->{$_}, $ancestors, $left)) }
      keys $value->%* };
}

# A copy of the attributes, as set
sub to_hash ($self) {
  return { $self->_values->%* };
}

sub is_empty ($self) {
  return !$self->_values->%*;
}

sub clone ($self) {
  return ref($self)->new(_values => { $self->_values->%* });
}

# Those of scopes in their order of precedence (global, isolation,
# current): later ones win
# (https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#scope-precedence)
sub merged ($class, @attributes) {
  return $class->new(_values => { map { $_->_values->%* } @attributes });
}

# The attributes of a log or metric: these, then those it was given, which
# take precedence. The protocol's own (see Sentry::Internal::Attributes/is_reserved)
# are not taken from scopes.
sub with ($self, $given) {
  return { $self->_applicable->%*, ref $given eq 'HASH' ? $given->%* : () };
}

# Adds these to the attributes of a span where it has none of its own
sub apply_to ($self, $attributes) {
  my $applicable = $self->_applicable;
  exists $attributes->{$_}
    or $attributes->{$_} = $applicable->{$_}
    for keys $applicable->%*;
  return $attributes;
}

sub _applicable ($self) {
  my $values = $self->_values;
  return { map { ($_ => $values->{$_}) }
    grep { !is_reserved($_) } keys $values->%* };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::Attributes - The attributes of a scope

=head1 SYNOPSIS

  my $attributes = Sentry::Internal::Scope::Attributes->new;
  $attributes->set('app.tenant' => 'acme')
    ->set_all({ 'app.cache.size' => { value => 512, unit => 'kibibyte' } })
    ->remove('app.tenant');

  my $merged = Sentry::Internal::Scope::Attributes->merged($global, $isolation, $current);
  my $log_attributes = $merged->with(\%given);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Holds the
L<attributes|https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/>
of a L<Sentry::Scope> (see L<Sentry::Scope/"set_attribute, set_attributes, remove_attribute">)
and applies them to logs, metrics and spans.

=head1 METHODS

=head2 set, set_all, remove

Set (copying lists and hashes, cycles broken as C<[Circular ~]>, at most
as many values per attribute as an event may have, see
L<Sentry::Internal::Normalizer>; C<undef> removes) and remove attributes;
return the object.

=head2 to_hash

A copy of the attributes as set.

=head2 is_empty

Whether there are none.

=head2 clone

A copy, independent of this one.

=head2 merged

  my $merged = Sentry::Internal::Scope::Attributes->merged(@in_order_of_precedence);

The attributes of several scopes, those of later ones taking precedence.

=head2 with

  my $attributes = $merged->with(\%given);

The attributes of a log or metric: these, and those given with it, which
take precedence. The protocol's own attributes (C<sentry.sdk.*>,
C<sentry.segment.*>, C<sentry.trace_lifecycle>,
C<sentry.timestamp.sequence>) are not taken from scopes.

=head2 apply_to

  $merged->apply_to($span_attributes);

Adds these to the attributes of a span where it has none of its own, but
for the protocol's own. Returns the attributes.

=cut
