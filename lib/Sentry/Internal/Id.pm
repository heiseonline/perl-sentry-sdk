package Sentry::Internal::Id;
use Sentry::Internal::Base;

use Carp                     qw(croak);
use Scalar::Util             qw(blessed weaken);
use Sentry::Internal::Random qw(random_bytes);

# Ids end up in headers and JSON, where they must be plain hex strings. An
# id of another kind is never equal; as numbers, long hex strings would be.
use overload
  '""' => sub ($self, @) { $self->to_string },
  eq => sub ($self, $other, @) {
    return (!blessed $other || ref $other eq ref $self)
    && $self->to_string eq "$other";
  },
  '=='     => sub (@) { croak 'Ids are compared with eq' },
  fallback => 1;

# Subclasses define BYTES, the length of the id, and KIND, what it
# identifies: reproducible ids (Sentry::Test::Ids) count each kind on its
# own

# All zeros is invalid in the W3C trace context: "no trace"
use constant _ZERO_IS_VALID => !!0;

# Where ids come from: random bytes, unless a test made them reproducible
# with use_source. Held weakly, like the source of Sentry::Internal::Clock.
my $Source;

sub source () {
  return $Source;
}

sub use_source ($source) {
  my $previous = $Source;
  $Source = $source;
  weaken $Source if ref $Source;
  return $previous;
}

sub generate ($class) {
  my ($kind, $length) = ($class->KIND, $class->BYTES);
  return $class->from_bytes(
    $Source ? $Source->id_bytes($kind, $length) : random_bytes($length));
}

sub from_bytes ($class, $bytes) {
  croak "$class needs @{[ $class->BYTES ]} bytes, not @{[ length $bytes ]}"
    if length $bytes != $class->BYTES;
  return $class->_new(unpack 'H*', $bytes);
}

# Lenient about case, strict about everything else
sub parse ($class, $string) {
  return $string if blessed $string && ref $string eq $class;
  return undef   if !defined $string || ref $string;
  my $hex    = $class->_hex_of($string) // return undef;
  my $digits = 2 * $class->BYTES;
  return undef if $hex                            !~ /\A[0-9a-fA-F]{$digits}\z/;
  return undef if !$class->_ZERO_IS_VALID && $hex !~ /[^0]/;
  return $class->_new(lc $hex);
}

sub to_string ($self) {
  return $self->{value};
}

sub TO_JSON ($self) {
  return $self->to_string;
}

# The hex digits of a string as written
sub _hex_of ($class, $string) {
  return $string;
}

sub _new ($class, $value) {
  return bless { value => $value }, $class;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Id - Internal: base class of the SDK's ids

=head1 SYNOPSIS

  my $trace_id = Sentry::Internal::Id::Trace->generate;
  my $span_id  = Sentry::Internal::Id::Span->parse($hex) // die 'invalid';
  my $event_id = Sentry::Internal::Id::Event->generate->to_string;

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. An
immutable id, which stringifies to its lowercase hex representation, also
in JSON: L<Sentry::Internal::Id::Trace>, L<Sentry::Internal::Id::Span> and the UUIDs of
L<Sentry::Internal::Id::Uuid>.

=head1 METHODS

=head2 generate

A new random id. While L<Sentry::Test::Ids> is active, the next of its
kind.

=head2 parse

The id of the given string, or C<undef> if it is no valid id (also if it
is all zeros, which the W3C trace context reserves as invalid; only
check-in ids may be all zeros). An id of the class itself is returned as
it is.

Ids compare with C<eq>, to ids of the same class and to strings; C<==>
dies.

=head2 from_bytes

The id of the given bytes; dies unless they are L</BYTES> long.

=head2 to_string

=head2 TO_JSON

The id as lowercase hex string.

=head2 BYTES

The length of the id in bytes, defined by each subclass.

=head2 KIND

What the id identifies, e.g. C<trace_id>, defined by each subclass.

=head1 FUNCTIONS

=head2 source

=head2 use_source

  my $previous = Sentry::Internal::Id::use_source($source);

Makes ids come from C<< $source->id_bytes($kind, $length) >> instead of
random bytes, until set to C<undef>. Held weakly. For
L<Sentry::Test::Ids>.

=cut
