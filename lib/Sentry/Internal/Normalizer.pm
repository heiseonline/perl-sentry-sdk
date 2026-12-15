package Sentry::Internal::Normalizer;
use Sentry::Internal::Base -base;

use B ();
use Hash::Util::FieldHash qw(fieldhash);
use List::Util qw(min);
use overload ();
use Scalar::Util qw(blessed refaddr);
use Sentry::Options ();
use Sentry::Internal::Text qw(truncate);
use Sentry::Internal::Try qw(try_catch);

# Lazy: most normalizers are made with all given (see for_event and
# for_attributes)
has depth => (
  is => 'lazy',
  default => sub { Sentry::Options->default('normalize_depth') },
);
has max_breadth => (
  is => 'lazy',
  default => sub { Sentry::Options->default('normalize_max_breadth') },
);
has max_value_length => (
  is => 'lazy',
  default => sub { Sentry::Options->default('max_value_length') },
);

# For data the application did not hand over, e.g. the variables of a
# frame, which normalizing must neither change nor spend much time on: the
# values visited are limited to this many, and neither TO_JSON (which may
# build big structures) nor tied containers (whose methods may do I/O) are
# called. Unlimited if undef.
has 'max_nodes';

# The values visited by a call of normalize or normalize_attributes:
# shared references (a list holding the same list 1000 times, each
# holding...) would otherwise expand exponentially within depth and
# breadth. Beyond it, lists and hashes are left out. Unlimited if undef.
has 'node_budget';

# Whether all calls share node_budget instead (false unless given), e.g.
# for the parts of one event. Not by default: a normalizer serving many
# calls (see for_attributes) would run out for good.
has 'shares_node_budget';

# What all calls have left of node_budget if they share it, else undef
has _shared_budget => (is => 'lazy', default => sub ($self) {
  return $self->shares_node_budget ? \(my $left = $self->node_budget) : undef;
});

# Values of the data of an event: even a value per few bytes is beyond the
# 1 MB of an event that Relay accepts
# Spec: foundations/envelopes/#size-limits
use constant MAX_EVENT_NODES => 100_000;

# What replaces a reference to an ancestor, lists and hashes left out, and
# what ends those cut to max_breadth (under its key in hashes)
use constant {
  CIRCULAR => '[Circular ~]',
  LEFT_OUT_ARRAY => '[Array]',
  LEFT_OUT_HASH => '[Object]',
  CUT => '[MaxProperties ~]',
  CUT_KEY => '...',
};

# For the parts of one event
sub for_event($class, $options) {
  return $class->new(
    depth => $options->normalize_depth,
    max_breadth => $options->normalize_max_breadth,
    max_value_length => $options->max_value_length,
    node_budget => MAX_EVENT_NODES,
    shares_node_budget => true,
  );
}

# Strings of attributes, which max_value_length does not limit (nor does
# it in sentry-python or sentry-javascript): integrations bound what they
# record (e.g. the values of a query), and spans are cut to fit the
# limit of a span item (see Sentry::Internal::Tracing::SpanSize), largest
# attributes first, as Relay trims them. This keeps a few big values
# whole. sentry-python's max_value_length was 100,000 until it
# dropped the limit.
use constant MAX_ATTRIBUTE_LENGTH => 100_000;

# For the attributes of the spans, logs and metrics of a client: one per
# options, which never change; forgotten with them
fieldhash my %For_options;

sub for_attributes($class, $options) {
  return $For_options{$options} //= $class->new(
    depth => $options->normalize_depth,
    max_breadth => $options->normalize_max_breadth,
    max_value_length => MAX_ATTRIBUTE_LENGTH,
    node_budget => MAX_EVENT_NODES,
  );
}

# Returns a copy of $data that can't bloat the event: cycles are broken,
# depth, breadth and the length of strings are limited, objects become their
# TO_JSON data or their string. Sentry::Internal::JSON encodes the rest.
sub normalize($self, $data) {
  my %context = (
    max_breadth => $self->max_breadth,
    max_value_length => $self->max_value_length,
    nodes_left => $self->max_nodes,
    budget => $self->_shared_budget // \(my $left = $self->node_budget),
    ancestors => {},
  );
  return _normalize(\%context, $data, $self->depth);
}

# Of the attributes of a span, log or metric: a copy, each value
# normalized, plain strings too, within one node_budget. Most are short
# plain values or booleans, which normalize would return as they are: they
# are taken without it.
sub normalize_attributes($self, $attributes) {
  my $max = $self->max_value_length;
  my ($depth, $max_nodes) = ($self->depth, $self->max_nodes);
  my %context = (
    max_breadth => $self->max_breadth,
    max_value_length => $max,
    budget => $self->_shared_budget // \(my $left = $self->node_budget),
    ancestors => {},
  );
  my %normalized;
  for my $key (keys $attributes->%*) {
    my $value = $attributes->{$key};

    # Measured as a copy: length would make a number a string to JSON
    # encoders (see Sentry::Internal::Value::is_number)
    my $copy = $value;
    my $is_kept = ref $copy
      ? blessed $copy && $copy->isa('JSON::PP::Boolean')
      : ref \$copy ne 'GLOB' &&
        (!defined $copy || !$max || length $copy <= $max);
    if ($is_kept) {
      $normalized{$key} = $value;
      next;
    }
    $context{nodes_left} = $max_nodes;
    $normalized{$key} = _normalize(\%context, $value, $depth);
  }
  return \%normalized;
}

# Runs for every value of every event: plain subroutines, no methods
sub _normalize($context, $value, $depth) {
  my $type = ref $value;
  my $is_bounded = defined $context->{nodes_left};
  $depth = 0 if $is_bounded && $context->{nodes_left}-- <= 0;
  my $budget = $context->{budget};
  $depth = 0 if defined $$budget && $$budget-- <= 0;
  if (!$type) {
    # A glob itself, e.g. *STDERR in a PSGI environment
    return ref \$value eq 'GLOB'
      ? "$value"
      : truncate($value, $context->{max_value_length});
  }

  # Booleans for Sentry::Internal::JSON; copies, as the data may be the application's
  if ($type eq 'SCALAR') {
    return $value if !$is_bounded;
    return is_boolean($$value) ? ($$value ? \1 : \0) : "$value";
  }

  my $ancestors = $context->{ancestors};
  my $address = refaddr $value;
  return CIRCULAR if $ancestors->{$address};

  # Only ancestors make a cycle: siblings may share a reference
  local $ancestors->{$address} = true; ## no critic (Variables::ProhibitLocalVars)

  return _object($context, $value, $depth, $is_bounded) if blessed $value;
  return _hash($context, $value, $depth, $is_bounded) if $type eq 'HASH';
  return _array($context, $value, $depth, $is_bounded) if $type eq 'ARRAY';

  # Code, glob and other references
  return "$value";
}

sub _object($context, $object, $depth, $is_bounded) {
  return $object if $object->isa('JSON::PP::Boolean');
  return truncate(_string($object, $is_bounded), $context->{max_value_length})
    if $is_bounded || !$object->can('TO_JSON');

  my ($data, $failed) = try_catch(
    sub { (scalar $object->TO_JSON, 0) },
    sub ($) { (undef, 1) },
  );
  return $failed
    ? truncate(_string($object), $context->{max_value_length})
    : _normalize($context, $data, $depth);
}

sub _hash($context, $hash, $depth, $is_bounded) {
  return LEFT_OUT_HASH
    if $depth <= 0 || is_iterated($hash) || ($is_bounded && tied $hash->%*);

  # A hash cut before (what integrations collect is normalized, scrubbed,
  # and normalized with all attributes of the span when it is sent): its
  # marker key, which sorts before most keys, must not take a key's place
  my $max = $context->{max_breadth};
  my $was_cut = _was_cut($hash);
  my ($keys, $more) = first_keys($hash, $max + $was_cut, $is_bounded);
  if ($was_cut) {
    my @keys = grep { $_ ne CUT_KEY } $keys->@*;
    ($keys, $more) = ([@keys > $max ? @keys[0 .. $max - 1] : @keys], true);
  }
  my %normalized =
    map { ($_ => _normalize($context, $hash->{$_}, $depth - 1)) } $keys->@*;
  $normalized{+CUT_KEY} = CUT if $more;
  return \%normalized;
}

# Without reading a key the hash lacks: restricted hashes (Hash::Util,
# fields) die on it
sub _was_cut($hash) {
  return false if !exists $hash->{+CUT_KEY};
  my $marker = $hash->{+CUT_KEY};
  return defined $marker && !ref $marker && $marker eq CUT;
}

sub _array($context, $array, $depth, $is_bounded) {
  return LEFT_OUT_ARRAY if $depth <= 0 || ($is_bounded && tied $array->@*);

  my $last = min($#$array, $context->{max_breadth} - 1);
  my @normalized =
    map { _normalize($context, $_, $depth - 1) } @$array[0 .. $last];
  push @normalized, CUT if $last < $#$array;
  return \@normalized;
}

# Also for Sentry::Internal::Stacktrace::LocalVariables, like is_iterated and own_string
sub is_boolean($value) {
  return !defined $value || $value eq '' || $value eq '0' || $value eq '1';
}

# Listing the keys resets the iterator of `each`: a loop iterating over the
# hash would start again, endlessly
sub is_iterated($hash) {
  return B::svref_2object($hash)->RITER != -1;
}

# The first $max keys in order, so that the same data shows the same keys
# (Perl's hash order varies from process to process), and whether there are
# more. Where the work must be bounded, any of a huge hash: sorting all keys
# takes time growing with it. Also for Sentry::Internal::Exception.
use constant _MAX_SORTED_KEYS => 256;

sub first_keys($hash, $max, $is_bounded = 1) {
  if (!$is_bounded || keys $hash->%* <= _MAX_SORTED_KEYS) {
    my @keys = sort keys $hash->%*;
    return ([splice @keys, 0, $max], !!@keys);
  }

  my @keys;
  while (@keys < $max && defined(my $key = each $hash->%*)) {
    push @keys, $key;
  }
  keys $hash->%*; # resets the iterator
  return ([sort @keys], 1);
}

# An overloaded stringification may die. Where the work must be bounded
# (local variables, taken at every die), only an object's own
# stringification is called: through fallback, Perl would convert it with
# its other overloads, e.g. a DBIx::Class result set by counting its rows
# in the database.
sub own_string($object) {
  return _string($object, true);
}

sub _string($object, $is_bounded = false) {
  return overload::StrVal($object)
    if $is_bounded && !overload::Method($object, '""');
  return try_catch(sub { "$object" }, sub ($) { overload::StrVal($object) });
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Normalizer - Internal: limits the data of events

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Copies
arbitrary data of contexts, extra data, the user, request data,
breadcrumbs and the attributes of spans, logs and metrics so that it
cannot break serialization or bloat the event:
cycles are broken, depth, breadth, string length and optionally the
number of values (per call or for all calls together) are limited,
objects become their C<TO_JSON> data or their
string. See
L<Sentry::SDK/"normalize_depth and normalize_max_breadth"> and
L<Sentry::SDK/"max_value_length">.

=cut
