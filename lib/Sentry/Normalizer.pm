package Sentry::Normalizer;
use Sentry::Base -base;

use POSIX           ();
use Scalar::Util    qw(blessed looks_like_number refaddr);
use Sentry::JSON    qw(false true);
use Sentry::Options ();
use Sentry::Util    qw(truncate);
use Sentry::Try     qw(try_catch);

has depth       => sub { Sentry::Options->default('normalize_depth') };
has max_breadth => sub { Sentry::Options->default('normalize_max_breadth') };
has max_value_length => sub { Sentry::Options->default('max_value_length') };

# Returns a copy of $data that every JSON encoder can serialize and that
# can't bloat the event: cycles are broken, depth, breadth and the length of
# strings are limited, objects become their TO_JSON data or their string.
sub normalize ($self, $data) {
  return $self->_normalize($data, $self->depth, {});
}

sub _normalize ($self, $value, $depth, $ancestors) {
  my $type = ref $value;
  return _finite(truncate($value, $self->max_value_length)) if !$type;

  # Booleans. JSON encoders only take \0 and \1 for them and die on others.
  return $$value ? true : false if $type eq 'SCALAR';

  my $address = refaddr $value;
  return '[Circular ~]' if $ancestors->{$address};

  # Only ancestors make a cycle: siblings may share a reference
  local $ancestors->{$address} = 1;    ## no critic (Variables::ProhibitLocalVars)

  if (blessed $value) {
    return $value if $value->isa('JSON::PP::Boolean');
    return "$value" unless $value->can('TO_JSON');

    my ($data, $failed)
      = try_catch(sub { (scalar $value->TO_JSON, 0) }, sub ($) { (undef, 1) });
    return $failed ? "$value" : $self->_normalize($data, $depth, $ancestors);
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

# JSON knows no infinity or NaN: JSON::PP would write invalid JSON
sub _finite ($value) {
  return $value if !looks_like_number($value);

  # Compare a copy: numeric use would make JSON encode a string as number
  my $number = $value;
  return $number != $number || abs $number > POSIX::DBL_MAX ? "$value" : $value;
}

1;
