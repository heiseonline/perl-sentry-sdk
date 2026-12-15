package Sentry::Internal::Tracing::IgnoreSpans;
use Sentry::Internal::Base -base;

use Hash::Util::FieldHash qw(fieldhash);
use List::Util qw(all any);
use Scalar::Util qw(blessed);
use Sentry::Internal::Attributes qw(typed_attribute);

# Spec: telemetry/spans/#filtering
# The option ignore_spans: strings and regexes matching span names, or
# filters of name and attributes ({ name => $pattern, attributes => {
# key => $value_or_pattern } }). Strings match values containing them,
# regexes match; other values must be equal, lists too: element by
# element, without patterns.
has patterns => (is => 'lazy', default => sub { [] });

# Dies with the reason if $value is no such pattern or list of them
sub parse($class, $value) {
  return $class->new(patterns => [
    map {
      ref $_ eq 'HASH' ? _parsed_filter($_) : _parsed_name($_)
    } ref $value eq 'ARRAY' ? $value->@* : $value,
  ]);
}

# An empty string would match every name
sub _parsed_name($pattern) {
  die "not a string or regex\n"
    if !defined $pattern || (ref $pattern && ref $pattern ne 'Regexp');
  die "an empty string would ignore every span\n" if !length $pattern;
  return $pattern;
}

# Plain values, booleans, regexes, and lists of plain values and booleans:
# anything else (undef, a hash, an object) would match no attribute or,
# like an empty string, every one
sub _parsed_attribute($key, $value) {
  my $what = "the attribute $key of a filter of ignore_spans";
  die "$what is no value, regex or list of values\n"
    if !(ref $value eq 'Regexp' || ref $value eq 'ARRAY' || _is_value($value));
  # Of a copy: on Perl before 5.36, length would make a number a string,
  # which then matches only strings
  die "$what would match every string\n"
    if !ref $value && !length(my $copy = $value);

  # The spec compares lists strictly: a regex in one would never match
  die "lists in a filter of ignore_spans match equal lists, without regexes\n"
    if ref $value eq 'ARRAY' && any { ref $_ eq 'Regexp' } $value->@*;
  die "$what is a list of other than values\n"
    if ref $value eq 'ARRAY' && !all { _is_value($_) } $value->@*;
  return $value;
}

sub _is_value($value) {
  return (
    defined $value &&
    (!ref $value ||
      ref $value eq 'SCALAR' ||
      (blessed $value && $value->isa('JSON::PP::Boolean')))
  );
}

sub _parsed_filter($filter) {
  my %filter = $filter->%*;
  my ($name, $attributes) = delete @filter{qw(name attributes)};
  die "unknown keys @{[ sort keys %filter ]} in a filter of ignore_spans\n"
    if %filter;
  die "a filter of ignore_spans needs a name or attributes\n"
    if !defined $name && !defined $attributes;
  die "the attributes of a filter of ignore_spans are no hash\n"
    if defined $attributes && ref $attributes ne 'HASH';

  return {
    defined $name ? (name => _parsed_name($name)) : (),
    attributes => {
      map { ($_ => _parsed_attribute($_, $attributes->{$_})) } sort keys(
        ($attributes // {})->%*
      ),
    },
  };
}

# Asked for per span: one per list, as validated in the options, which
# never change. A copy: holding the list itself would keep it, and with it
# its entry, alive forever.
fieldhash my %Of_patterns;

sub of($class, $patterns) {
  return $Of_patterns{$patterns} //= $class->new(patterns => [$patterns->@*]);
}

# Whether the option ignore_spans of $options (Sentry::Options) matches a
# span of that name and attributes
sub in_options($class, $options, $name, $attributes) {
  my $patterns = $options->ignore_spans;
  return !!($patterns &&
    $patterns->@* &&
    $class->of($patterns)->matches($name, $attributes));
}

# Whether a span about to start, or a root span once its route is known,
# is ignored
sub matches($self, $name, $attributes = {}) {
  return !!any {
    ref $_ eq 'HASH'
      ? _matches_filter($_, $name, $attributes)
      : _matches_text($_, $name)
  } $self->patterns->@*;
}

sub _matches_filter($filter, $name, $attributes) {
  return false
    if exists $filter->{name} && !_matches_text($filter->{name}, $name);
  my $expected = $filter->{attributes};
  return !!all {
    exists $attributes->{$_} &&
      _matches_value($expected->{$_}, $attributes->{$_})
  } keys $expected->%*;
}

sub _matches_text($pattern, $text) {
  return false if !defined $text;
  return ref $pattern eq 'Regexp'
    ? !!($text =~ $pattern)
    : index($text, $pattern) >= 0;
}

# A string or regex matches string values as text; other patterns match
# values of their type (as sent) and value: 42 matches 42, not "42"
sub _matches_value($expected, $value) {
  return false if !defined $value;
  if (ref $expected eq 'ARRAY') {
    return false if ref $value ne 'ARRAY' || $expected->@* != $value->@*;
    return !!all { _equals($expected->[$_], $value->[$_]) } 0 .. $expected->$#*;
  }
  return false if ref $value eq 'ARRAY';
  return _equals($expected, $value)
    if ref $expected ne 'Regexp' &&
      typed_attribute($expected)->{type} ne 'string';
  my $typed = typed_attribute($value);
  return (
    $typed->{type} eq 'string' &&
    _matches_text($expected, $typed->{value})
  );
}

sub _equals($expected, $value) {
  return false if !defined $value || ref $expected eq 'Regexp';
  my ($wanted, $typed) = map { typed_attribute($_) } $expected, $value;
  return (
    $wanted->{type} eq $typed->{type} &&
    "$wanted->{value}" eq "$typed->{value}"
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::IgnoreSpans - Internal: the patterns of ignore_spans

=head1 SYNOPSIS

  my $ignored = Sentry::Internal::Tracing::IgnoreSpans->parse([
    'health',
    { attributes => { 'sentry.op' => 'cache.get' } },
  ]);
  $ignored->matches('GET /healthz', {}); # true

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
patterns of L<Sentry::SDK/"ignore_spans">: validated where the options
are, matched where spans start, by the same rules.

=head1 ATTRIBUTES

=head2 patterns

The strings, regexes and filters, as validated.

=head1 METHODS

=head2 parse

  my $ignored = Sentry::Internal::Tracing::IgnoreSpans->parse($value);

The patterns of a value given as option. Dies with the reason if it is
none.

=head2 of

  my $ignored = Sentry::Internal::Tracing::IgnoreSpans->of(
    $options->ignore_spans,
  );

The patterns of a list already parsed, the same for the same list.

=head2 in_options

  my $ignored = Sentry::Internal::Tracing::IgnoreSpans->in_options(
    $options,
    $name,
    \%attributes,
  );

Whether the option C<ignore_spans> matches a span of the name and
attributes.

=head2 matches

  $ignored->matches($name, \%attributes);

Whether one of the patterns matches a span of the name and attributes.

=cut
