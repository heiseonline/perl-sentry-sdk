package Sentry::Tracing::Id;
use Sentry::Base;

use Sentry::Util qw(random_hex);

# Ids end up in headers and JSON, where they must be plain hex strings
use overload
  '""'     => sub ($self, @) { $self->to_string },
  eq       => sub ($self, $other, @) { $self->to_string eq "$other" },
  fallback => 1;

# Subclasses define _HEX_LENGTH, the length of the id in hex digits, and
# _KIND, what it identifies (see Sentry::Util::uuid4)

sub generate ($class) {
  return $class->_new(random_hex($class->_HEX_LENGTH, $class->_KIND));
}

# Lenient about case like the W3C trace context, strict about everything else
sub parse ($class, $string) {
  return undef if !defined $string || ref $string;

  # All zeros is invalid in the W3C trace context: "no trace"
  my $length = $class->_HEX_LENGTH;
  return undef if $string !~ /\A[0-9a-fA-F]{$length}\z/ || $string !~ /[^0]/;

  return $class->_new(lc $string);
}

sub to_string ($self) {
  return $self->{value};
}

sub TO_JSON ($self) {
  return $self->to_string;
}

sub _new ($class, $value) {
  return bless { value => $value }, $class;
}

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::Id - Internal: base class of trace and span ids

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. An
immutable id, which stringifies to its lowercase hex representation, also in
JSON. See L<Sentry::Tracing::TraceId> and L<Sentry::Tracing::SpanId>.

=head1 METHODS

=head2 generate

  my $id = Sentry::Tracing::TraceId->generate;

A new random id.

=head2 parse

  my $id = Sentry::Tracing::TraceId->parse($hex) // die 'invalid';

The id of the given hex string, or C<undef> if it is no valid id (also if
it is all zeros, which the W3C trace context reserves as invalid).

=head2 to_string

The id as lowercase hex string.

=cut
