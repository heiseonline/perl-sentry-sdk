package Sentry::Internal::Id::Uuid;
use Sentry::Internal::Base 'Sentry::Internal::Id';

use constant BYTES => 16;

# [index, mask, bits] of the bytes holding the version (4) and the variant
# (RFC 4122)
use constant _VERSION_4_BITS => ([6, 0x0f, 0x40], [8, 0x3f, 0x80]);

sub from_bytes($class, $bytes) {
  my @bytes = unpack 'C*', $bytes;
  for my $bits (_VERSION_4_BITS) {
    my ($index, $mask, $set) = $bits->@*;
    $bytes[$index] = $bytes[$index] & $mask | $set;
  }
  return $class->SUPER::from_bytes(pack 'C*', @bytes);
}

# 8-4-4-4-12, as UUIDs are usually written
sub to_uuid($self) {
  return join '-', unpack 'A8 A4 A4 A4 A12', $self->to_string;
}

# With or without dashes
sub parse($class, $string) {
  return $class->SUPER::parse(_without_dashes($string));
}

sub _without_dashes($string) {
  return $string
    if !defined $string ||
      ref $string ||
      $string !~
        /\A[[:xdigit:]]{8}(?:-?[[:xdigit:]]{4}){3}-?[[:xdigit:]]{12}\z/;
  return $string =~ tr/-//dr;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Id::Uuid - Internal: base class of ids that are UUIDs

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A UUID,
which stringifies to 32 hex digits without dashes, as Sentry writes event
ids. Generated ones are random UUIDs (version 4). L<Sentry::Internal::Id/parse> also takes them
with dashes and of any version. See L<Sentry::Internal::Id::Event>,
L<Sentry::Internal::Id::CheckIn> and L<Sentry::Internal::Id::Session>.

=head1 METHODS

Those of L<Sentry::Internal::Id>, and:

=head2 from_bytes

As L<Sentry::Internal::Id/from_bytes>, with the bits of a random UUID (version 4)
set.

=head2 parse

As L<Sentry::Internal::Id/parse>, also of UUIDs with dashes.

=head2 to_uuid

The UUID with dashes, e.g. C<00000000-0000-4000-8000-000000000001>.

=cut
