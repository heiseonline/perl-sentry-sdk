package Sentry::FeatureFlags;
use Sentry::Base -base;

use B              ();
use Scalar::Util   qw(blessed);
use Sentry::JSON   qw(false true);
use Sentry::Logger qw(logger);

# https://develop.sentry.dev/sdk/foundations/client/integrations/feature-flags/
# As sentry-python's FlagBuffer: the flags evaluated last, at most CAPACITY.

use constant CAPACITY => 100;

has _results => sub { {} };    # flag => native boolean
has _order   => sub { [] };    # the flags, least recently evaluated first

sub set ($self, $flag, $result) {
  $result = $self->checked($flag, $result) // return $self;
  my ($results, $order) = ($self->_results, $self->_order);
  $order->@* = grep { $_ ne $flag } $order->@* if exists $results->{$flag};
  push $order->@*, $flag;
  $results->{$flag} = $result;
  delete $results->{ shift $order->@* } while $order->@* > CAPACITY;
  return $self;
}

# https://develop.sentry.dev/sdk/foundations/client/integrations/feature-flags/#add-feature-flag:
# non-booleans MUST be rejected. Perl has no strict booleans, so the
# results of comparisons (native booleans), JSON booleans, \0 and \1
# (booleans elsewhere in the SDK) and 0 and 1 count; other text would be
# true by Perl's truth, e.g. 'off'. Returns the result as native boolean,
# or undef with a warning.
sub checked ($class, $flag, $result) {
  my $name = defined $flag && !ref $flag ? $flag : '';
  if (!length $name) {
    logger->warn('Ignoring a feature flag without name');
    return undef;
  }
  my $boolean = _boolean_of($result);
  logger->warn("Ignoring the feature flag '$name': its result "
      . _described($result)
      . ' is no boolean')
    if !defined $boolean;
  return $boolean;
}

sub _described ($value) {
  return 'undef'                           if !defined $value;
  return 'a ' . ref($value) . ' reference' if ref $value;
  return "'$value'";
}

sub _boolean_of ($value) {
  return undef                if !defined $value;
  return _boolean_of($$value) if ref $value eq 'SCALAR' && !ref $$value;
  return !!$value      if blessed $value && $value->isa('JSON::PP::Boolean');
  return undef         if ref $value;
  return $value eq '1' if $value eq '0' || $value eq '1';

  # The false of comparisons is '' and 0 at once: a number, unlike ''
  return !!0
    if $value eq ''
    && B::svref_2object(\$value)->FLAGS & (B::SVf_IOK | B::SVf_NOK);
  return undef;
}

sub entries ($self) {
  my $results = $self->_results;
  return [map { +{ flag => $_, result => $results->{$_} } } $self->_order->@*];
}

sub clear ($self) {
  $self->_results({});
  $self->_order([]);
  return $self;
}

sub is_empty ($self) {
  return !$self->_order->@*;
}

sub clone ($self) {
  return Sentry::FeatureFlags->new(
    _results => { $self->_results->%* },
    _order   => [$self->_order->@*],
  );
}

# Like sentry-python merging scopes: the flags of later buffers count as
# evaluated after those of earlier ones
sub merged ($class, @buffers) {
  my $merged = $class->new;
  for my $buffer (@buffers) {
    $merged->set($_->{flag}, $_->{result}) for $buffer->entries->@*;
  }
  return $merged;
}

sub to_context ($self) {
  return {
    values => [
      map { +{ flag => $_->{flag}, result => $_->{result} ? true : false } }
        $self->entries->@*
    ],
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::FeatureFlags - The feature flags evaluated in a scope

=head1 SYNOPSIS

  Sentry::SDK->add_feature_flag('new-checkout' => $flags->enabled('new-checkout'));

=head1 DESCRIPTION

Holds the results of the feature flags evaluated last, at most
L</CAPACITY>. Each scope has one (see
L<Sentry::Scope/ATTRIBUTES>); errors and messages get those of the
scopes in effect as C<flags> context. Applications use
L<Sentry::SDK/"add_feature_flag">.

=head1 CONSTANTS

=head2 CAPACITY

100, the number of flags kept. Evaluating one more drops the one
evaluated longest ago; evaluating a flag again makes it the most recent.

=head1 METHODS

=head2 set

  $flags->set($flag, $result);

Records the result of a flag, if it is a boolean (see L</checked>).
Returns the object.

=head2 checked

  my $boolean = Sentry::FeatureFlags->checked($flag, $result);

The result as native boolean, or C<undef> with a warning if the flag has
no name or the result is no boolean. Booleans are the results of
comparisons, JSON booleans, C<\1> and C<\0>, and C<1> and C<0>; other
text, also C<'off'>, is not.

=head2 clear

Forgets all flags. Returns the object.

=head2 entries

The flags as C<< [{ flag => $name, result => $boolean }, ...] >>, the one
evaluated longest ago first.

=head2 is_empty

True if no flag was recorded.

=head2 clone

A copy, independent of the original.

=head2 merged

  my $flags = Sentry::FeatureFlags->merged(@buffers);

A new object with the flags of all, those of later ones counting as
evaluated more recently.

=head2 to_context

The C<flags> context of an event, with JSON booleans.

=cut
