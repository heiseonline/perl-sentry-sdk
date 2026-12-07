package Sentry::Internal::JSON;
use Sentry::Internal::Base;

use Exporter              qw(import);
use overload              ();
use POSIX                 ();
use Scalar::Util          qw(blessed looks_like_number refaddr);
use Sentry::Internal::Try qw(try_catch);

our @EXPORT_OK = qw(decode_json encode_json false true);

# Cpanel::JSON::XS is optional and much faster; 3.0201 is the first with
# JSON::PP's booleans (JSON::PP::Boolean objects), which both codecs encode
# and decode. JSON::PP is loaded only without it: it would cost every
# process about a MB, the sender process too. Keys are sorted, so that equal
# data gives equal bytes.
my ($Codec, $True, $False);

BEGIN {
  my $class
    = eval { require Cpanel::JSON::XS; Cpanel::JSON::XS->VERSION('3.0201') }
    ? 'Cpanel::JSON::XS'
    : do { require JSON::PP; 'JSON::PP' };
  $Codec = $class->new;
  $Codec->$_(1) for qw(utf8 canonical allow_nonref);
  ($True, $False) = ($Codec->decode('true'), $Codec->decode('false'));
}

use constant true  => $True;
use constant false => $False;

# Both codecs die beyond 512 levels
use constant _MAX_DEPTH => 500;

sub encode_json ($data) {
  return $Codec->encode(_jsonable($data, _MAX_DEPTH, {}));
}

# Text that needs no look at its characters
use constant _NON_ASCII => qr/[^\x00-\x7f]/;

# What the codecs would die on, encode as null or, JSON::PP, as invalid JSON
# becomes what Mojo::JSON made of it: data that cannot be encoded must
# never cost the whole event. Cycles and what is too deep become null.
sub _jsonable ($value, $depth, $ancestors) {
  no warnings 'recursion';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  my $type = ref $value;
  if (!$type) {

    # Every value of every payload passes here: numbers and ASCII text, the
    # most, without a call
    return $value          if !defined $value;
    return _finite($value) if looks_like_number($value);
    return $value          if $value !~ _NON_ASCII;
    return _unicode($value);
  }
  return undef if $depth <= 0;

  my $address = refaddr $value;
  return undef if $ancestors->{$address};
  local $ancestors->{$address} = 1;    ## no critic (Variables::ProhibitLocalVars)

  if (blessed $value) {
    return $value          if $value->isa('JSON::PP::Boolean');
    return _string($value) if !$value->can('TO_JSON');

    my ($data, $failed)
      = try_catch(sub { (scalar $value->TO_JSON, 0) }, sub ($) { (undef, 1) });
    return $failed ? _string($value) : _jsonable($data, $depth, $ancestors);
  }

  return {
    map { (($_ =~ _NON_ASCII ? _unicode($_) : $_) =>
        _jsonable($value->{$_}, $depth - 1, $ancestors)) } keys $value->%*
    }
    if $type eq 'HASH';
  return [map { _jsonable($_, $depth - 1, $ancestors) } $value->@*]
    if $type eq 'ARRAY';
  return $$value ? true : false if $type eq 'SCALAR';
  return "$value";
}

# An overloaded stringification may die
sub _string ($object) {
  return _unicode(
    try_catch(sub {"$object"}, sub ($) { overload::StrVal($object) }));
}

# A regex rather than tr: before perl 5.32, a tr of code points beyond 255
# loads utf8_heavy.pl and re.pm when compiled, in every process.
use constant _NO_SCALAR_VALUE => qr/[^\x{0}-\x{D7FF}\x{E000}-\x{10FFFF}]/;

# Byte strings (from CGI parameters, DBI, die messages of code without
# "use utf8") that are valid UTF-8 are taken as such: the codecs would read
# their bytes as Latin-1 and encode each twice. Other byte strings are
# Latin-1. Characters that are no Unicode scalar values (lone surrogates,
# beyond U+10FFFF) become U+FFFD: Cpanel::JSON::XS dies on them, JSON::PP
# writes invalid UTF-8. Perl's lax utf8::decode makes them of client bytes.
# Valid strings stay the same scalar, so that numbers stay numbers.
sub _unicode ($string) {
  return $string if !defined $string;
  if (!utf8::is_utf8($string)) {
    return $string if $string !~ /[\x80-\xff]/;
    my $decoded = $string;
    return $string if !utf8::decode($decoded);
    $string = $decoded;
  }
  my $invalid = _NO_SCALAR_VALUE;
  return $string if $string !~ $invalid;
  return $string =~ s/$invalid/\x{FFFD}/gr;
}

# JSON knows no infinity or NaN. For what looks like a number.
sub _finite ($value) {

  # Numeric use of a string would make the codecs write it as number
  my $number = $value;
  return $number != $number || abs $number > POSIX::DBL_MAX ? "$value" : $value;
}

sub decode_json ($bytes) {
  return $Codec->decode($bytes);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::JSON - Internal: JSON for the SDK's payloads

=head1 SYNOPSIS

  use Sentry::Internal::JSON qw(decode_json encode_json false true);

  my $bytes = encode_json({ handled => false });

=head1 DESCRIPTION

Internal. Encodes to and decodes from UTF-8 bytes with L<Cpanel::JSON::XS>
3.0201 or newer if it is installed, else with the core module L<JSON::PP>.
Keys are sorted. Like L<Mojo::JSON>, encoding never fails on data: objects
become their C<TO_JSON> data or their string, references to scalars
booleans, other references, infinity and NaN strings, and cycles and data
nested deeper than 500 levels C<null>.
Strings without Perl's UTF-8 flag (bytes, e.g. from CGI parameters, DBI or
die messages of code without C<use utf8>) are taken as UTF-8 if they are
valid UTF-8, otherwise as Latin-1; keys too. Characters that are no Unicode
scalar values become U+FFFD.
Both codecs give the same JSON, apart from the formatting of floating point
numbers. C<true> and C<false> are L<JSON::PP::Boolean>
values, which both decode JSON booleans to.

=cut
