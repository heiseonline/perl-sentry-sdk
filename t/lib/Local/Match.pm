package Local::Match;
use Sentry::Internal::Base;

use Data::Dumper ();
use Exporter 'import';
use Scalar::Util qw(blessed looks_like_number reftype);
use Test::More   ();

our @EXPORT_OK = qw(is_matching anything of_type number integer uuid hex_id
  timestamp iso_timestamp string_matching bag);

# is_deeply with matchers for what a test cannot know exactly (ids, times,
# numbers of the machine): the whole object is compared, its unknown parts
# by kind. Deliberately without partial matchers (e.g. a hash that must
# contain some keys): what the test does not name is a difference.
#
#   is_matching $event,
#     { event_id => uuid(), timestamp => timestamp(), message => 'hi', ... };

sub is_matching ($got, $expected, $name = undef) {
  my $difference = _difference($got, $expected, '');
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  return !!1 if Test::More::ok(!$difference, $name);
  my ($path, $got_value, $expected_value) = @$difference;
  $path = "->$path" if $path =~ /\A[\[{]/;
  Test::More::diag("    Structures begin differing at:\n"
      . "         \$got$path = $got_value\n"
      . "    \$expected$path = $expected_value");
  return !!0;
}

# Matchers

# Any value but undef
sub anything () {
  return _matcher('anything()', sub ($got) { defined $got });
}

# A reference of the type (HASH, ARRAY, CODE ...) or an object of the
# class or its subclasses
sub of_type ($type) {
  return _matcher(
    "of_type('$type')",
    sub ($got) {
      blessed $got ? $got->isa($type) : ref $got eq $type;
    }
  );
}

sub number () {
  return _matcher('number()', sub ($got) { _is_number($got) });
}

# As JSON writes them: no sign but minus, no leading zeros
sub integer () {
  return _matcher(
    'integer()',
    sub ($got) {
      defined $got && !ref $got && $got =~ /\A-?(?:0|[1-9][0-9]*)\z/;
    }
  );
}

# A UUID as Sentry has them: 32 hex digits, lowercase, with or without
# the dashes
sub uuid () {
  return _matcher(
    'uuid()',
    sub ($got) {
      defined $got
        && !ref $got
        && ( $got =~ /\A[0-9a-f]{32}\z/
          || $got =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/);
    }
  );
}

# Lowercase hex digits of the length, e.g. 16 for a span id
sub hex_id ($length) {
  return _matcher(
    "hex_id($length)",
    sub ($got) {
      defined $got && !ref $got && $got =~ /\A[0-9a-f]{$length}\z/;
    }
  );
}

# Seconds since the epoch, as the SDK writes them
sub timestamp () {
  return _matcher('timestamp()', sub ($got) { _is_number($got) && $got >= 0 });
}

# RFC 3339, e.g. 2026-12-05T10:32:54.185Z
sub iso_timestamp () {
  return _matcher(
    'iso_timestamp()',
    sub ($got) {
      defined $got
        && !ref $got
        && $got
        =~ /\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})\z/;
    }
  );
}

sub string_matching ($regex) {
  return _matcher("string_matching($regex)",
    sub ($got) { defined $got && !ref $got && $got =~ $regex });
}

# The items in any order (each one matched by one element), and no other
sub bag (@items) {
  return _matcher(
    'bag(' . join(', ', map { _describe($_) } @items) . ')',
    sub ($got) {
      ref $got eq 'ARRAY' && @$got == @items && _assign([@items], [@$got]);
    }
  );
}

# Whether each expected item matches another element, trying each
# assignment: an early item may take the element a later one needs
sub _assign ($items, $elements) {
  return !!1 if !@$items;
  my ($item, @rest) = @$items;
  for my $index (0 .. $#$elements) {
    next if _difference($elements->[$index], $item, '');
    my @others = @$elements;
    splice @others, $index, 1;
    return !!1 if _assign(\@rest, \@others);
  }
  return !!0;
}

sub _matcher ($description, $test) {
  return bless { description => $description, test => $test },
    'Local::Match::Matcher';
}

sub _is_number ($value) {
  return
       defined $value
    && !ref $value
    && looks_like_number($value)
    && $value == $value
    && $value !~ /\A[+-]?inf/i;
}

# Comparison

# undef if $got matches, else [path, got, expected] of the first
# difference, the values described for diagnostics
sub _difference ($got, $expected, $path) {
  if (blessed $expected && $expected->isa('Local::Match::Matcher')) {
    return undef if $expected->{test}->($got);
    return [$path, _describe($got), $expected->{description}];
  }
  return _scalar_difference($got, $expected, $path)
    if !ref $expected || _is_boolean($expected) || _is_boolean($got);

  my $type = reftype $expected;
  return [$path, _describe($got), _describe($expected)]
    if !ref $got || reftype $got ne $type;

  # Unlike is_deeply: an object of another class is another object
  return [$path, 'an object of ' . ref $got, 'an object of ' . ref $expected]
    if (blessed $expected || blessed $got) && ref $got ne ref $expected;
  return _array_difference($got, $expected, $path) if $type eq 'ARRAY';
  return _hash_difference($got, $expected, $path)  if $type eq 'HASH';
  return _difference($$got, $$expected, "\${$path}")
    if $type eq 'SCALAR' || $type eq 'REF';
  return $got == $expected
    ? undef
    : [$path, _describe($got), _describe($expected)];
}

sub _array_difference ($got, $expected, $path) {
  my $last = @$got > @$expected ? $#$got : $#$expected;
  for my $index (0 .. $last) {
    my $at = "$path\[$index]";
    return [$at, _describe($got->[$index]), 'Does not exist']
      if $index > $#$expected;
    return [$at, 'Does not exist', _describe($expected->[$index])]
      if $index > $#$got;
    my $difference = _difference($got->[$index], $expected->[$index], $at);
    return $difference if $difference;
  }
  return undef;
}

sub _hash_difference ($got, $expected, $path) {
  my %keys = map { ($_ => 1) } keys %$got, keys %$expected;
  for my $key (sort keys %keys) {
    my $at = $path . '{' . ($key =~ /\A\w+\z/ ? $key : _dump($key)) . '}';
    return [$at, _describe($got->{$key}), 'Does not exist']
      if !exists $expected->{$key};
    return [$at, 'Does not exist', _describe($expected->{$key})]
      if !exists $got->{$key};
    my $difference = _difference($got->{$key}, $expected->{$key}, $at);
    return $difference if $difference;
  }
  return undef;
}

# Strings compare as strings, as with is_deeply (!!0 is not 0). Only a
# JSON boolean of decoded data compares by truth: it equals perl's own
# (!!1, !!0) and 1, 0 and '', the forms the SDK's data has before it is
# sent
sub _scalar_difference ($got, $expected, $path) {
  return undef if _scalar_equal($got, $expected);
  return [$path, _describe($got), _describe($expected)];
}

sub _scalar_equal ($got, $expected) {
  if (_is_boolean($got) || _is_boolean($expected)) {
    my ($left, $right) = map { _as_boolean($_) } $got, $expected;
    return defined $left && defined $right && $left == $right;
  }
  return !!0 if ref $got;
  return !defined $got && !defined $expected
    if !defined $got || !defined $expected;
  return $got eq $expected;
}

sub _is_boolean ($value) {
  return !!(
    blessed $value
    && ( $value->isa('JSON::PP::Boolean')
      || $value->isa('Types::Serialiser::Boolean'))
  );
}

sub _as_boolean ($value) {
  return $value ? 1 : 0 if _is_boolean($value);
  return undef          if !defined $value || ref $value;
  return $value eq '1' ? 1 : $value =~ /\A0?\z/ ? 0 : undef;
}

sub _describe ($value) {
  return 'undef' if !defined $value;
  return $value->{description}
    if blessed $value && $value->isa('Local::Match::Matcher');
  return $value ? 'true' : 'false' if _is_boolean($value);
  return _dump(ref $value ? $value : "$value");
}

# On one line, escaped: a line break or quote would garble the diagnostics
sub _dump ($value) {
  local $Data::Dumper::Indent   = 0;
  local $Data::Dumper::Terse    = 1;
  local $Data::Dumper::Sortkeys = 1;
  local $Data::Dumper::Useqq    = 1;
  return Data::Dumper::Dumper($value);
}

1;
