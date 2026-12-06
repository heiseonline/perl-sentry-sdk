package Sentry::Id::Uuid;
use Sentry::Base 'Sentry::Id';

use constant BYTES => 16;

# [index, mask, bits] of the bytes holding the version (4) and the variant
# (RFC 4122)
use constant _VERSION_4_BITS => ([6, 0x0f, 0x40], [8, 0x3f, 0x80]);

# The nil UUID updates the latest check-in in progress:
# https://develop.sentry.dev/sdk/telemetry/check-ins/#zero-uuid-update
use constant _ZERO_IS_VALID => !!1;

sub from_bytes ($class, $bytes) {
  my @bytes = unpack 'C*', $bytes;
  for my $bits (_VERSION_4_BITS) {
    my ($index, $mask, $set) = $bits->@*;
    $bytes[$index] = $bytes[$index] & $mask | $set;
  }
  return $class->SUPER::from_bytes(pack 'C*', @bytes);
}

# 8-4-4-4-12, as UUIDs are usually written
sub to_uuid ($self) {
  return join '-', unpack 'A8 A4 A4 A4 A12', $self->to_string;
}

# With or without dashes
sub _hex_of ($class, $string) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  return undef
    if $string
    !~ /\A[[:xdigit:]]{8}(?:-?[[:xdigit:]]{4}){3}-?[[:xdigit:]]{12}\z/;
  return $string =~ tr/-//dr;
}

1;

=encoding utf8

=head1 NAME

Sentry::Id::Uuid - Internal: base class of ids that are UUIDs

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A UUID,
which stringifies to 32 hex digits without dashes, as Sentry writes event
ids. Generated ones are random UUIDs (version 4). L</parse> also takes them
with dashes, of any version, and the nil UUID. See L<Sentry::Id::Event>,
L<Sentry::Id::CheckIn> and L<Sentry::Id::Session>.

=head1 METHODS

Those of L<Sentry::Id>, and:

=head2 from_bytes

As L<Sentry::Id/from_bytes>, with the bits of a random UUID (version 4)
set.

=head2 to_uuid

The UUID with dashes, e.g. C<00000000-0000-4000-8000-000000000001>.

=cut
