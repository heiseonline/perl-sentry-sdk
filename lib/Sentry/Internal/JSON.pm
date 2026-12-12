package Sentry::Internal::JSON;
use Sentry::Internal::Base;

use Exporter                 qw(import);
use overload                 ();
use Scalar::Util             qw(blessed isdual looks_like_number refaddr);
use Sentry::Internal::Random qw(random_bytes);
use Sentry::Internal::Try    qw(try_catch);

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

# Both codecs write a floating point number as perl stringifies it, with 15
# significant digits (NV_DIG): an epoch with microseconds has 16, so
# timestamps lost their microseconds and spans their order. A number that
# needs more goes to the codec as a placeholder string, replaced by its
# digits in the JSON. The placeholders differ per process: no text of the
# data can pass for one.
use constant _DIGITS => length(1 / 3) - length '0.';
use constant _FORMAT => '%.' . _DIGITS . 'g';
use constant _PLACEHOLDER => 'sentry-number-'
  . unpack('H*', random_bytes(8)) . '-';
use constant _PLACED => qr/"${\ _PLACEHOLDER}([0-9]+)"/;

sub encode_json ($data) {
  my @numbers;
  my $json = $Codec->encode(_jsonable($data, _MAX_DEPTH, {}, \@numbers));
  $json =~ s/${\ _PLACED}/$numbers[$1]/g if @numbers;
  return $json;
}

# Text that needs no look at its characters
use constant _NON_ASCII => qr/[^\x00-\x7f]/;

# What the codecs would die on, encode as null or, JSON::PP, as invalid JSON
# becomes what Mojo::JSON made of it: data that cannot be encoded must
# never cost the whole event. Cycles and what is too deep become null.
#
# Most of a payload needs nothing: plain hashes and arrays of finite numbers
# and ASCII text. A container whose values all stay as they are goes to the
# codec itself; only those with something to change are copied, so the
# caller's data stays as it was either way.
sub _jsonable ($value, $depth, $ancestors, $numbers) {
  no warnings 'recursion';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  my $type = ref $value;
  return _is_as_is($value) ? $value : _scalar($value, $numbers) if !$type;
  return undef                                                  if $depth <= 0;

  my $address = refaddr $value;
  return undef if $ancestors->{$address};
  local $ancestors->{$address} = 1;    ## no critic (Variables::ProhibitLocalVars)

  if (blessed $value) {
    return $value          if $value->isa('JSON::PP::Boolean');
    return _string($value) if !$value->can('TO_JSON');

    my ($data, $failed)
      = try_catch(sub { (scalar $value->TO_JSON, 0) }, sub ($) { (undef, 1) });
    return $failed
      ? _string($value)
      : _jsonable($data, $depth, $ancestors, $numbers);
  }

  return _hash($value, $depth - 1, $ancestors, $numbers)  if $type eq 'HASH';
  return _array($value, $depth - 1, $ancestors, $numbers) if $type eq 'ARRAY';
  return $$value ? true : false                           if $type eq 'SCALAR';
  return "$value";
}

# Every value of every payload passes here: finite numbers the codecs
# write whole and ASCII text stay. Infinity and NaN look like numbers, JSON
# knows neither. Of a copy: numeric use would make the codecs write a
# string as number. Text that looks like a number is a dualvar once used as
# one (by $value - $value), which the codecs write from its text: isdual
# tells it at a fraction of the cost of B's flags, before the costlier
# sprintf.
sub _is_as_is ($value) {
  return !defined $value
    || (
      looks_like_number($value)
      ? $value - $value == 0
      && ( $value == int $value
        || isdual($value)
        || sprintf(_FORMAT, $value) == $value)
      : $value !~ _NON_ASCII
    );
}

sub _scalar ($value, $numbers) {
  return _unicode($value) if !looks_like_number($value);
  return "$value"         if $value - $value != 0;
  push @$numbers, _digits($value);
  return _PLACEHOLDER . $#$numbers;
}

# The fewest digits that give the same number back: at most two more than
# perl's for doubles, three for long doubles. Of fractions only: %g would
# round integers beyond 2**53.
use constant _MORE_DIGITS => 3;

sub _digits ($number) {
  my $digits;
  for my $count (_DIGITS + 1 .. _DIGITS + _MORE_DIGITS) {
    $digits = sprintf '%.*g', $count, $number;
    last if $digits == $number;
  }
  return $digits;
}

# The values of containers, without a call for those that stay (see
# _is_as_is). Tied containers are read once, into a copy: their methods may
# return other values each time, or do I/O.
sub _hash ($hash, $depth, $ancestors, $numbers) {
  no warnings 'recursion';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return {
    map { (($_ !~ _NON_ASCII ? $_ : _unicode($_)) =>
        _jsonable($hash->{$_}, $depth, $ancestors, $numbers)) } keys $hash->%*
    }
    if tied %$hash;

  my $copy;
  for my $key (keys $hash->%*) {
    my $value    = $hash->{$key};
    my $json_key = $key !~ _NON_ASCII ? $key : _unicode($key);
    if (ref $value) {
      my $jsonable = _jsonable($value, $depth, $ancestors, $numbers);
      next
        if ref $jsonable
        && refaddr $jsonable == refaddr $value
        && $json_key eq $key;
      $value = $jsonable;
    } elsif (
      !defined $value
      || (
        looks_like_number($value)
        ? $value - $value == 0
          && ( $value == int $value
            || isdual($value)
            || sprintf(_FORMAT, $value) == $value)
        : $value !~ _NON_ASCII
      )
    ) {
      next if $json_key eq $key;
      $value = $hash->{$key};
    } else {
      $value = _scalar($value, $numbers);
    }
    $copy //= {%$hash};
    delete $copy->{$key};
    $copy->{$json_key} = $value;
  }
  return $copy // $hash;
}

sub _array ($array, $depth, $ancestors, $numbers) {
  no warnings 'recursion';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return [map { _jsonable($_, $depth, $ancestors, $numbers) } $array->@*]
    if tied @$array;

  my $copy;
  for my $index (0 .. $#$array) {
    my $value = $array->[$index];
    if (ref $value) {
      my $jsonable = _jsonable($value, $depth, $ancestors, $numbers);
      next if ref $jsonable && refaddr $jsonable == refaddr $value;
      $value = $jsonable;
    } elsif (
      !defined $value
      || (
        looks_like_number($value)
        ? $value - $value == 0
          && ( $value == int $value
            || isdual($value)
            || sprintf(_FORMAT, $value) == $value)
        : $value !~ _NON_ASCII
      )
    ) {
      next;
    } else {
      $value = _scalar($value, $numbers);
    }
    $copy //= [@$array];
    $copy->[$index] = $value;
  }
  return $copy // $array;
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
Fractions keep all their digits, also those perl stringifies with fewer
(epoch seconds with microseconds); floating point integers beyond 15
digits do not. Both codecs give the same JSON, apart
from the formatting of floating point numbers. C<true> and C<false> are
L<JSON::PP::Boolean> values, which both decode JSON booleans to.

=cut
