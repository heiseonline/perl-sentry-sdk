package Sentry::FeatureFlags;
use Sentry::Base -base;

use Sentry::JSON qw(false true);

# The flags context of events:
# https://develop.sentry.dev/sdk/data-model/event-payloads/contexts/
# As sentry-python's FlagBuffer: the flags evaluated last, at most CAPACITY.

use constant CAPACITY => 100;

has _results => sub { {} };    # flag => native boolean
has _order   => sub { [] };    # the flags, least recently evaluated first

# Sentry knows boolean flags only: a result is taken as Perl takes it
sub set ($self, $flag, $result) {
  my ($results, $order) = ($self->_results, $self->_order);
  $order->@* = grep { $_ ne $flag } $order->@* if exists $results->{$flag};
  push $order->@*, $flag;
  $results->{$flag} = !!$result;
  delete $results->{ shift $order->@* } while $order->@* > CAPACITY;
  return $self;
}

sub entries ($self) {
  my $results = $self->_results;
  return [map { +{ flag => $_, result => $results->{$_} } } $self->_order->@*];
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
L</CAPACITY>, like C<FlagBuffer> of sentry-python. Each scope has one (see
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

Records the result of a flag, taken as boolean by Perl's truth (C<0>,
C<''> and C<undef> are false). Returns the object.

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
