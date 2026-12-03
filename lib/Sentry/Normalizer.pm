package Sentry::Normalizer;
use Sentry::Base -base;

use B               ();
use List::Util      qw(min);
use overload        ();
use Scalar::Util    qw(blessed refaddr);
use Sentry::Options ();
use Sentry::Util    qw(truncate);
use Sentry::Try     qw(try_catch);

has depth       => sub { Sentry::Options->default('normalize_depth') };
has max_breadth => sub { Sentry::Options->default('normalize_max_breadth') };
has max_value_length => sub { Sentry::Options->default('max_value_length') };

# Returns a copy of $data that can't bloat the event: cycles are broken,
# depth, breadth and the length of strings are limited, objects become their
# TO_JSON data or their string. Sentry::JSON encodes the rest.
sub normalize ($self, $data) {
  my %context = (
    max_breadth      => $self->max_breadth,
    max_value_length => $self->max_value_length,
    ancestors        => {},
  );
  return _normalize(\%context, $data, $self->depth);
}

# Runs for every value of every event: plain subroutines, no methods
sub _normalize ($context, $value, $depth) {
  my $type = ref $value;
  if (!$type) {
    # A glob itself, e.g. *STDERR in a PSGI environment
    return
      ref \$value eq 'GLOB'
      ? "$value"
      : truncate($value, $context->{max_value_length});
  }

  return $value if $type eq 'SCALAR';    # booleans for Sentry::JSON

  my $ancestors = $context->{ancestors};
  my $address   = refaddr $value;
  return '[Circular ~]' if $ancestors->{$address};

  # Only ancestors make a cycle: siblings may share a reference
  local $ancestors->{$address} = 1;      ## no critic (Variables::ProhibitLocalVars)

  return _object($context, $value, $depth) if blessed $value;
  return _hash($context, $value, $depth)   if $type eq 'HASH';
  return _array($context, $value, $depth)  if $type eq 'ARRAY';

  # Code, glob and other references
  return "$value";
}

sub _object ($context, $object, $depth) {
  return $object          if $object->isa('JSON::PP::Boolean');
  return _string($object) if !$object->can('TO_JSON');

  my ($data, $failed)
    = try_catch(sub { (scalar $object->TO_JSON, 0) }, sub ($) { (undef, 1) });
  return $failed ? _string($object) : _normalize($context, $data, $depth);
}

sub _hash ($context, $hash, $depth) {
  return '[Object]' if $depth <= 0 || _is_iterated($hash);

  my @keys       = sort keys $hash->%*;
  my %normalized = map { ($_ => _normalize($context, $hash->{$_}, $depth - 1)) }
    splice @keys, 0, $context->{max_breadth};
  $normalized{'...'} = '[MaxProperties ~]' if @keys;
  return \%normalized;
}

sub _array ($context, $array, $depth) {
  return '[Array]' if $depth <= 0;

  my $last = min($#$array, $context->{max_breadth} - 1);
  my @normalized
    = map { _normalize($context, $_, $depth - 1) } @$array[0 .. $last];
  push @normalized, '[MaxProperties ~]' if $last < $#$array;
  return \@normalized;
}

# Listing the keys resets the iterator of `each`: a loop iterating over the
# hash would start again, endlessly
sub _is_iterated ($hash) {
  return B::svref_2object($hash)->RITER != -1;
}

# An overloaded stringification may die
sub _string ($object) {
  return try_catch(sub {"$object"}, sub ($) { overload::StrVal($object) });
}

1;

=encoding utf8

=head1 NAME

Sentry::Normalizer - Internal: limits the data of events

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Copies
arbitrary data of contexts, extra data, the user, request data,
breadcrumbs and spans so that it cannot break serialization or bloat the event:
cycles are broken, depth, breadth and string length are limited, objects
become their C<TO_JSON> data or their string. See
L<Sentry::SDK/"normalize_depth and normalize_max_breadth"> and
L<Sentry::SDK/"max_value_length">.

=cut
