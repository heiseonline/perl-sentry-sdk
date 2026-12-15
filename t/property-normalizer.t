use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(characters dumped for_all same);
use Scalar::Util qw(blessed);
use Sentry::Internal::JSON qw(decode_json encode_json);
use Sentry::Internal::Normalizer ();
use constant CUT => Sentry::Internal::Normalizer::CUT;
use Sentry::Internal::Value qw(is_number);

# Whatever data the application hands over, the normalizer returns plain
# data within its limits: see the examples in normalizer.t

# Longer than its markers and the names of references, which it does
# not cut
sub normalizer($random) {
  return Sentry::Internal::Normalizer->new(
    depth => $random->between(0, 5),
    max_breadth => $random->between(1, 5),
    max_value_length => $random->between(32, 60),
    $random->chance(0.3) ? (max_nodes => $random->between(1, 30)) : (),
  );
}

# Hashes, lists, plain values and booleans (JSON's or references to
# scalars), nothing else, within the limits; the path for what is wrong
sub limits_violated(
  $normalizer,
  $value,
  $depth = $normalizer->depth,
  $path = '',
) {
  my $type = ref $value;
  if (!$type) {
    return undef if !defined $value || is_number($value);
    return ref \$value eq 'GLOB'
      ? "$path is a glob"
      : length characters($value) > $normalizer->max_value_length
        ? "$path is longer than max_value_length"
        : undef;
  }
  return undef
    if $type eq 'SCALAR' || blessed $value && $value->isa('JSON::PP::Boolean');
  return "$path is a $type" if $type ne 'HASH' && $type ne 'ARRAY';
  return "$path is deeper than depth" if $depth <= 0;

  my @keys = $type eq 'HASH' ? sort keys %$value : 0 .. $#$value;
  my $cut =
    $type eq 'HASH'
      ? exists $value->{'...'}
      : @keys && ($value->[-1] // '') eq CUT;
  return "$path is broader than max_breadth"
    if @keys - ($cut ? 1 : 0) > $normalizer->max_breadth;
  for my $key (@keys) {
    my $child = $type eq 'HASH' ? $value->{$key} : $value->[$key];
    my $violated = limits_violated(
      $normalizer,
      $child,
      $depth - 1,
      "$path/$key",
    );
    return $violated if $violated;
  }
  return undef;
}

describe 'Sentry::Internal::Normalizer' => sub {
  it 'returns plain data within its limits' => sub {
    for_all 'within limits',
      sub ($random) { (normalizer($random), $random->perl_data) },
      sub ($normalizer, $data) {
        my $violated = limits_violated(
          $normalizer,
          $normalizer->normalize($data),
        );
        die "$violated\n" if $violated;
        1;
      };
  };

  it 'returns data that encodes to JSON and back' => sub {
    for_all 'encodable',
      sub ($random) { (normalizer($random), $random->perl_data) },
      sub ($normalizer, $data) {
        my $json = encode_json($normalizer->normalize($data));
        encode_json(decode_json($json)) eq $json;
      };
  };

  it 'changes nothing it already normalized' => sub {
    for_all 'idempotent',
      sub ($random) { (normalizer($random), $random->perl_data) },
      sub ($normalizer, $data) {
        my $normalized = $normalizer->normalize($data);
        same $normalizer->normalize($normalized), $normalized;
      };
  };

  # Numbers by their flags too, which Data::Dumper does not show
  it 'normalizes each attribute like normalize' => sub {
    for_all 'attributes',
      sub ($random) {
        (normalizer($random), {
          map { ($random->text(8) => $random->perl_data) } 1 .. 4,
        });
      },
      sub ($normalizer, $attributes) {
        my $normalized = $normalizer->normalize_attributes($attributes);
        my %expected = map {
          ($_ => $normalizer->normalize($attributes->{$_}))
        } keys $attributes->%*;
        same [map { [$_, is_number($_)] } @$normalized{sort keys %expected}],
          [map { [$_, is_number($_)] } @expected{sort keys %expected}];
      };
  };

  it 'leaves the data it normalizes as it was' => sub {
    for_all 'no mutation',
      sub ($random) { (normalizer($random), $random->perl_data) },
      sub ($normalizer, $data) {
        my $before = dumped($data);
        $normalizer->normalize($data);
        same dumped($data), $before;
      };
  };
};

runtests;
