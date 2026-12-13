package Local::Conformance;
use Sentry::Internal::Base;

use Exporter qw(import);
use FindBin ();
use lib "$FindBin::RealBin/../../schema/lib";
use B ();
use Local::PayloadFields ();
use Local::PayloadSchema ();
use Sentry::Internal::JSON qw(decode_json);
use Test::More ();

our @EXPORT_OK = qw(envelope_problems conforms);

# Whether the bytes of an envelope are what Sentry takes: each item and the
# envelope headers valid against the schemas of schema/ (draft 7), every
# integer an integer as Relay parses it, and the attributes of spans, logs
# and metrics of the type sentry-conventions gives them.

eval {
  require JSON::Schema::Modern;
  1;
} or do {
  my $why = 'JSON::Schema::Modern is not installed (cpanfile, develop)';
  die "$why\n" if $ENV{CI};
  Test::More::plan(skip_all => $why);
};

use constant _URI => 'urn:sentry-perl:payload-schema';

my $Schema = Local::PayloadSchema->new;
my $Validator = JSON::Schema::Modern->new(specification_version => 'draft7');
$Validator->add_schema(_URI, $Schema->schema);

# The problems of an envelope, as text; none if it conforms
sub envelope_problems($bytes) {
  my ($header, $rest) = split /\n/, $bytes, 2;
  my (@items, @problems);
  while (defined $rest && length $rest) {
    (my $item_header, $rest) = split /\n/, $rest, 2;
    my $length =
      decode_json($item_header)->{length} // return 'an item without length';
    push @items, [$item_header, substr $rest, 0, $length, ''];
    $rest =~ s/\A\n//;
  }
  return 'an envelope without items' if !@items;

  my $first = decode_json($items[0][0])->{type};
  my $headers_of =
    $Schema->envelope_header_definition($first) //
    return "items of type $first, which the SDK does not send";
  my $headers = decode_json($header);
  push @problems,
    _problems('envelope headers', "/definitions/$headers_of", $headers),
    _integer_problems(
      'envelope headers',
      Local::PayloadFields::ENVELOPE_HEADERS->{$first},
      $headers,
    );

  for my $index (0 .. $#items) {
    my ($item_header, $payload) = $items[$index]->@*;
    my $type = decode_json($item_header)->{type};
    if (!$Schema->item_definition($type)) {
      push @problems, "item $index: unknown type $type";
      next;
    }
    my $item = [
      decode_json($item_header),
      $type eq 'attachment' ? $payload : decode_json($payload),
    ];
    my $types = Local::PayloadFields::ITEMS->{$type};
    push @problems,
      _problems("item $index ($type)", $Schema->item_pointer($type), $item),
      (
        map {
          _integer_problems(
            "item $index ($type)",
            $types->[$_],
            $item->[$_],
            "/$_",
          )
        } 0, 1
      ),
      _attribute_problems("item $index ($type)", $item->[1]);
  }
  return @problems;
}

sub _problems($what, $pointer, $data) {
  my $result = $Validator->evaluate($data, _URI . "#$pointer");
  return if $result->valid;
  return map { "$what: " . $_->stringify } $result->errors;
}

# Relay's serde types take no floating point number for an integer, not
# even 42.0, which JSON Schema counts as integer. The decoders give a
# number written with fraction or exponent as floating point number.
sub _integer_problems($what, $type, $data, $path = '') {
  return if !defined $type || !defined $data;
  if (!ref $type) {
    return if $type ne Local::PayloadFields::INTEGER || ref $data;
    my $flags = B::svref_2object(\$data)->FLAGS;
    return if $flags & B::SVf_IOK && !($flags & B::SVf_NOK);
    return "$what: '$path': $data is no integer";
  }
  my ($kind, @rest) = @$type;
  if ($kind eq Local::PayloadFields::ARRAY) {
    return if ref $data ne 'ARRAY';
    return map {
      _integer_problems($what, $rest[0], $data->[$_], "$path/$_")
    } 0 .. $data->$#*;
  }
  return if ref $data ne 'HASH';
  my ($fields, $other) = @rest;
  if ($kind eq Local::PayloadFields::UNION) {
    my $tag = $data->{$rest[0]} // return;
    (undef, $fields, $other) = ($rest[1]{$tag} // return)->@*;
  }
  return map {
    _integer_problems($what, $fields->{$_} // $other, $data->{$_}, "$path/$_")
  } sort keys %$data;
}

# sentry-conventions: string, boolean, integer, double, string[] ...
sub _attribute_problems($what, $payload) {
  return if ref $payload ne 'HASH' || ref $payload->{items} ne 'ARRAY';
  my $types = $Schema->conventions;
  my @problems;
  for my $index (0 .. $payload->{items}->$#*) {
    my $item = $payload->{items}[$index];
    my @links = ref $item->{links} eq 'ARRAY' ? $item->{links}->@* : ();
    for my $attributes ($item->{attributes}, map { $_->{attributes} } @links) {
      next if ref $attributes ne 'HASH';
      for my $key (sort keys %$attributes) {
        my $expected = $types->{$key} // next;
        $expected = 'array' if $expected =~ /\[\]\z/;
        my $type = $attributes->{$key}{type} // '';
        push @problems,
          "$what: item $index: attribute $key is $type, sentry-conventions " .
            $Schema->versions->{sentry_conventions} .
            " says $expected"
          if $type ne $expected;
      }
    }
  }
  return @problems;
}

# A test that the envelope conforms, with the problems as diagnostics
sub conforms($bytes, $name) {
  my @problems = envelope_problems($bytes);
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  return (
    Test::More::ok(!@problems, $name) ||
    Test::More::diag(join "\n", @problems, "in: $bytes")
  );
}

1;
