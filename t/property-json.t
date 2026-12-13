use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(characters dumped for_all same);
use Scalar::Util qw(blessed);
use Sentry::Internal::JSON qw(decode_json encode_json json_false json_true);
use Sentry::Internal::Value qw(is_number);

# Encoding never fails on data and keeps what JSON can hold: see the
# examples in json.t

# What JSON can hold: hashes, lists, null, booleans, finite numbers and
# text
sub json_data($random, $depth = 3) {
  my @plain = (
    sub ($) { undef },
    sub ($r) { $r->chance(0.5) ? json_true : json_false },
    sub ($r) { $r->between(-2 ** 40, 2 ** 40) },
    sub ($r) { $r->text },
  );
  return $random->one_of(@plain) if $depth <= 0;
  my $child = sub ($r) { json_data($r, $depth - 1) };
  return $random->one_of(
    @plain,
    sub ($r) { [$r->list($child, 5)] },
    sub ($r) {
      # Keys that read as the same text are one key in JSON
      my %by_text = map {
        my $key = $r->text(8);
        (as_text($key) => [$key, $child->($r)]);
      } 1 .. $r->below(6);
      return +{ map { $_->@* } values %by_text };
    },
  );
}

# Text as JSON holds it: bytes that are UTF-8 (as perl reads it) are taken
# as such, others as Latin-1, and what is no Unicode scalar value
# (surrogates, beyond U+10FFFF) becomes U+FFFD
sub as_text($string) {
  return (
    characters($string) =~
    s/[\x{D800}-\x{DFFF}\x{110000}-\x{7FFFFFFF}]/\x{FFFD}/gr
  );
}

# The data as it comes back from JSON: text as characters, numbers and
# strings told apart
sub as_decoded($data) {
  my $type = ref $data;
  return [map { as_decoded($_) } @$data] if $type eq 'ARRAY';
  return { map { (as_text($_) => as_decoded($data->{$_})) } keys %$data }
    if $type eq 'HASH';
  return $data ? 'true' : 'false' if blessed $data;
  return $data if !defined $data;
  return is_number($data) ? ['number', 0 + $data] : ['string', as_text($data)];
}

describe 'Sentry::Internal::JSON' => sub {
  it 'encodes any data to JSON that decodes' => sub {
    for_all 'never dies',
      sub ($random) { $random->perl_data },
      sub ($data) {
        decode_json(encode_json($data));
        1;
      };
  };

  it 'encodes what JSON can hold as it is' => sub {
    for_all 'round trip',
      sub ($random) { json_data($random) },
      sub ($data) {
        same as_decoded(decode_json(encode_json($data))), as_decoded($data);
      };
  };

  it 'leaves the data it encodes as it was, numbers and strings too' => sub {
    for_all 'no mutation',
      sub ($random) { $random->perl_data },
      sub ($data) {
        my @before = (dumped($data), dumped(as_decoded_kinds($data)));
        encode_json($data);
        same [dumped($data), dumped(as_decoded_kinds($data))], \@before;
      };
  };
};

# Which values are numbers and which strings, of plain hashes and lists
sub as_decoded_kinds($data, $seen = {}) {
  my $type = ref $data;
  return !defined $data ? 'undef' : is_number($data) ? 'number' : 'string'
    if !$type;
  return $type if blessed $data || $seen->{$data}++;
  return [map { as_decoded_kinds($_, $seen) } @$data] if $type eq 'ARRAY';
  return { map { ($_ => as_decoded_kinds($data->{$_}, $seen)) } keys %$data }
    if $type eq 'HASH';
  return $type;
}

runtests;
