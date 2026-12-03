package Sentry::Normalizer;
use Sentry::Base -base;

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
  return $self->_normalize($data, $self->depth, {});
}

sub _normalize ($self, $value, $depth, $ancestors) {
  my $type = ref $value;
  return truncate($value, $self->max_value_length) if !$type;
  return $value if $type eq 'SCALAR';    # booleans for Sentry::JSON

  my $address = refaddr $value;
  return '[Circular ~]' if $ancestors->{$address};

  # Only ancestors make a cycle: siblings may share a reference
  local $ancestors->{$address} = 1;      ## no critic (Variables::ProhibitLocalVars)

  if (blessed $value) {
    return $value if $value->isa('JSON::PP::Boolean');
    return _string($value) unless $value->can('TO_JSON');

    my ($data, $failed)
      = try_catch(sub { (scalar $value->TO_JSON, 0) }, sub ($) { (undef, 1) });
    return $failed
      ? _string($value)
      : $self->_normalize($data, $depth, $ancestors);
  }

  if ($type eq 'HASH') {
    return '[Object]' if $depth <= 0;

    my @keys = sort keys $value->%*;
    my %normalized
      = map { ($_ => $self->_normalize($value->{$_}, $depth - 1, $ancestors)) }
      splice @keys, 0, $self->max_breadth;
    $normalized{'...'} = '[MaxProperties ~]' if @keys;
    return \%normalized;
  }

  if ($type eq 'ARRAY') {
    return '[Array]' if $depth <= 0;

    my @items = $value->@*;
    my @normalized
      = map { $self->_normalize($_, $depth - 1, $ancestors) } splice @items, 0,
      $self->max_breadth;
    push @normalized, '[MaxProperties ~]' if @items;
    return \@normalized;
  }

  # Code, glob and other references
  return "$value";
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
