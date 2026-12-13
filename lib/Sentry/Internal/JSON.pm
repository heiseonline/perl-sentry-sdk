package Sentry::Internal::JSON;
use Sentry::Internal::Base;

use Exporter qw(import);
use overload ();
use Scalar::Util qw(blessed looks_like_number refaddr);
use Sentry::Internal::Try qw(try_catch);

our @EXPORT_OK = qw(decode_json encode_json json_false json_true);

# Cpanel::JSON::XS is optional and much faster; 3.0201 is the first with
# JSON::PP's booleans (JSON::PP::Boolean objects), which both codecs encode
# and decode. JSON::PP is loaded only without it: it would cost every
# process about a MB, the sender process too. Keys are sorted, so that equal
# data gives equal bytes. Both print floats with 15 significant digits,
# which leaves epoch timestamps 10 microseconds, far below what spans of Perl code
# take, so not worth a pass of its own over the JSON.
my ($Codec, $True, $False);

BEGIN {
  my $class = try_catch(
    sub {
      require Cpanel::JSON::XS;
      Cpanel::JSON::XS->VERSION('3.0201');
      'Cpanel::JSON::XS';
    },
    sub ($) {
      require JSON::PP;
      'JSON::PP';
    },
  );
  $Codec = $class->new;
  $Codec->$_(1) for qw(utf8 canonical allow_nonref);
  ($True, $False) = ($Codec->decode('true'), $Codec->decode('false'));
}

use constant json_true => $True;
use constant json_false => $False;

# Both codecs die beyond 512 levels
use constant _MAX_DEPTH => 500;

sub encode_json($data) {
  my $jsonable = _jsonable($data, _MAX_DEPTH, {});

  # A failure is the SDK's own, for no handler of the application. eval,
  # not try_catch: it runs for every payload.
  local ($@, $SIG{__DIE__}); ## no critic (Variables::RequireInitializationForLocalVars)
  my $json;
  return $json if eval {
    $json = $Codec->encode($jsonable);
    1;
  };
  return $Codec->encode(_globs_as_strings($jsonable));
}

# Globs (*STDERR, e.g. of a PSGI environment) pass _jsonable as the ASCII
# text they stringify to, which Cpanel::JSON::XS refuses. Looking for them
# in every value would slow down every payload: only a failed encoding
# does.
sub _globs_as_strings($value) {
  no warnings 'recursion'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  my $type = ref $value;
  return ref \$value eq 'GLOB' ? "$value" : $value if !$type;
  return [map { _globs_as_strings($_) } $value->@*] if $type eq 'ARRAY';
  return { map { ($_ => _globs_as_strings($value->{$_})) } keys $value->%* }
    if $type eq 'HASH';
  return $value;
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
sub _jsonable($value, $depth, $ancestors) {
  no warnings 'recursion'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  my $type = ref $value;
  return _is_as_is($value) ? $value : _scalar($value) if !$type;
  return undef if $depth <= 0;

  my $address = refaddr $value;
  return undef if $ancestors->{$address};
  local $ancestors->{$address} = true; ## no critic (Variables::ProhibitLocalVars)

  if (blessed $value) {
    return $value if $value->isa('JSON::PP::Boolean');
    return _string($value) if !$value->can('TO_JSON');

    my ($data, $failed) = try_catch(
      sub { (scalar $value->TO_JSON, 0) },
      sub ($) { (undef, 1) },
    );
    return $failed ? _string($value) : _jsonable($data, $depth, $ancestors);
  }

  return _hash($value, $depth - 1, $ancestors) if $type eq 'HASH';
  return _array($value, $depth - 1, $ancestors) if $type eq 'ARRAY';
  return $$value ? json_true : json_false if $type eq 'SCALAR';
  return "$value";
}

# Every value of every payload passes here: finite numbers and ASCII text
# stay. Infinity and NaN look like numbers, JSON knows neither. Of a copy:
# numeric use would make the codecs write a string as number.
sub _is_as_is($value) {
  return (
    !defined $value ||
    (looks_like_number($value) ? $value - $value == 0 : $value !~ _NON_ASCII)
  );
}

sub _scalar($value) {
  return looks_like_number($value) ? "$value" : _unicode($value);
}

# The values of containers, without a call for those that stay (see
# _is_as_is). Tied containers are read once, into a copy: their methods may
# return other values each time, or do I/O.
sub _hash($hash, $depth, $ancestors) {
  no warnings 'recursion'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return {
    map {
      (
        ($_ !~ _NON_ASCII ? $_ : _unicode($_)) => _jsonable(
          $hash->{$_},
          $depth,
          $ancestors,
        ),
      )
    } keys $hash->%*,
  } if tied %$hash;

  my $copy;
  for my $key (keys $hash->%*) {
    my $value = $hash->{$key};
    my $json_key = $key !~ _NON_ASCII ? $key : _unicode($key);
    if (ref $value) {
      my $jsonable = _jsonable($value, $depth, $ancestors);
      next
        if ref $jsonable &&
          refaddr $jsonable == refaddr $value && $json_key eq $key;
      $value = $jsonable;
    } elsif (
      !defined $value ||
      (looks_like_number($value) ? $value - $value == 0 : $value !~ _NON_ASCII)
    ) {
      next if $json_key eq $key;
      $value = $hash->{$key};
    } else {
      $value = _scalar($value);
    }
    $copy //= { %$hash };
    delete $copy->{$key};
    $copy->{$json_key} = $value;
  }
  return $copy // $hash;
}

sub _array($array, $depth, $ancestors) {
  no warnings 'recursion'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return [map { _jsonable($_, $depth, $ancestors) } $array->@*] if tied @$array;

  my $copy;
  for my $index (0 .. $#$array) {
    my $value = $array->[$index];
    if (ref $value) {
      my $jsonable = _jsonable($value, $depth, $ancestors);
      next if ref $jsonable && refaddr $jsonable == refaddr $value;
      $value = $jsonable;
    } elsif (
      !defined $value ||
      (looks_like_number($value) ? $value - $value == 0 : $value !~ _NON_ASCII)
    ) {
      next;
    } else {
      $value = _scalar($value);
    }
    $copy //= [@$array];
    $copy->[$index] = $value;
  }
  return $copy // $array;
}

# An overloaded stringification may die
sub _string($object) {
  return _unicode(
    try_catch(sub { "$object" }, sub ($) { overload::StrVal($object) }),
  );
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
sub _unicode($string) {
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

sub decode_json($bytes) {
  return $Codec->decode($bytes);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::JSON - Internal: JSON for the SDK's payloads

=head1 SYNOPSIS

  use Sentry::Internal::JSON qw(decode_json encode_json json_false json_true);

  my $bytes = encode_json({ handled => json_false });

=head1 DESCRIPTION

Internal. Encodes to and decodes from UTF-8 bytes with L<Cpanel::JSON::XS>
3.0201 or newer if it is installed, else with the core module L<JSON::PP>.
Keys are sorted. Like L<Mojo::JSON>, encoding never fails on data: objects
become their C<TO_JSON> data or their string, references to scalars
booleans, other references, globs, infinity and NaN strings, and cycles and data
nested deeper than 500 levels C<null>.
Strings without Perl's UTF-8 flag (bytes, e.g. from CGI parameters, DBI or
die messages of code without C<use utf8>) are taken as UTF-8 if they are
valid UTF-8, otherwise as Latin-1; keys too. Characters that are no Unicode
scalar values become U+FFFD.
Both codecs give the same JSON, apart from the formatting of floating point
numbers. C<json_true> and C<json_false> are L<JSON::PP::Boolean>
values, which both decode JSON booleans to.

=cut
