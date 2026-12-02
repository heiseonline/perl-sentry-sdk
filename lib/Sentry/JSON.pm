package Sentry::JSON;
use Sentry::Base;

use Exporter qw(import);
use JSON::PP ();

our @EXPORT_OK = qw(decode_json encode_json false true);

# JSON::PP's booleans: Cpanel::JSON::XS encodes and decodes them too, so
# payloads are the same with and without it
use constant true  => JSON::PP::true;
use constant false => JSON::PP::false;

# Cpanel::JSON::XS is optional and much faster. Keys are sorted, so that
# equal data gives equal bytes. Objects become their TO_JSON data, others
# null; event data is normalized beforehand (Sentry::Normalizer).
my $Codec = do {
  my $class
    = eval { require Cpanel::JSON::XS; 1 } ? 'Cpanel::JSON::XS' : 'JSON::PP';
  my $codec = $class->new;
  $codec->$_(1)
    for qw(utf8 canonical allow_nonref allow_blessed convert_blessed);
  $codec;
};

sub encode_json ($data) {
  return $Codec->encode($data);
}

sub decode_json ($bytes) {
  return $Codec->decode($bytes);
}

1;

=encoding utf8

=head1 NAME

Sentry::JSON - Internal: JSON for the SDK's payloads

=head1 SYNOPSIS

  use Sentry::JSON qw(decode_json encode_json false true);

  my $bytes = encode_json({ handled => false });

=head1 DESCRIPTION

Internal. Encodes to and decodes from UTF-8 bytes with L<Cpanel::JSON::XS>
if it is installed, else with the core module L<JSON::PP>, with the same
result. Keys are sorted. C<true> and C<false> are L<JSON::PP::Boolean>
values, which both decode JSON booleans to.

=cut
