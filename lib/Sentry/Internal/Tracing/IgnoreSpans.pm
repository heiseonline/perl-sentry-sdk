package Sentry::Internal::Tracing::IgnoreSpans;
use Sentry::Internal::Base;

use Exporter                     qw(import);
use List::Util                   qw(all any);
use Sentry::Internal::Attributes qw(typed_attribute);

our @EXPORT_OK = qw(is_ignored_span);

# https://develop.sentry.dev/sdk/telemetry/spans/#ignorespans
# Whether the option ignore_spans (validated by Sentry::Options) matches a
# span about to start: its name, or a filter of name and attributes. Strings
# match values containing them, regexes match; other values must be equal,
# lists too: element by element, without patterns.
sub is_ignored_span ($patterns, $name, $attributes = {}) {
  return !!any {
    ref $_ eq 'HASH'
      ? _matches_filter($_, $name, $attributes)
      : _matches_text($_, $name)
  } $patterns->@*;
}

sub _matches_filter ($filter, $name, $attributes) {
  return !!0
    if exists $filter->{name} && !_matches_text($filter->{name}, $name);
  my $expected = $filter->{attributes};
  return !!all {
    exists $attributes->{$_}
      && _matches_value($expected->{$_}, $attributes->{$_})
  } keys $expected->%*;
}

sub _matches_text ($pattern, $text) {
  return !!0 if !defined $text;
  return
    ref $pattern eq 'Regexp'
    ? !!($text =~ $pattern)
    : index($text, $pattern) >= 0;
}

# A string or regex matches string values as text; other patterns match
# values of their type (as sent) and value: 42 matches 42, not "42"
sub _matches_value ($expected, $value) {
  return !!0 if !defined $value;
  if (ref $expected eq 'ARRAY') {
    return !!0 if ref $value ne 'ARRAY' || $expected->@* != $value->@*;
    return !!all { _equals($expected->[$_], $value->[$_]) } 0 .. $expected->$#*;
  }
  return !!0 if ref $value eq 'ARRAY';
  return _equals($expected, $value)
    if ref $expected ne 'Regexp'
    && typed_attribute($expected)->{type} ne 'string';
  my $typed = typed_attribute($value);
  return $typed->{type} eq 'string'
    && _matches_text($expected, $typed->{value});
}

sub _equals ($expected, $value) {
  return !!0 if !defined $value || ref $expected eq 'Regexp';
  my ($wanted, $typed) = map { typed_attribute($_) } $expected, $value;
  return $wanted->{type} eq $typed->{type}
    && "$wanted->{value}" eq "$typed->{value}";
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::IgnoreSpans - Internal: matches spans against ignore_spans

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<is_ignored_span(\@patterns, $name, \%attributes)> tells whether the
option L<Sentry::SDK/"ignore_spans"> matches a span before it starts.

=cut
