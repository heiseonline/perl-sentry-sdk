package Sentry::Tracing::IgnoreSpans;
use Sentry::Base;

use Exporter           qw(import);
use List::Util         qw(all any);
use Sentry::Attributes qw(typed_attribute);

our @EXPORT_OK = qw(is_ignored_span);

# https://develop.sentry.dev/sdk/telemetry/spans/#ignorespans
# Whether the option ignore_spans (validated by Sentry::Options) matches a
# span about to start: its name, or a filter of name and attributes. Strings
# match values containing them, regexes match; other values must be equal,
# lists element by element.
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
    return !!all { _matches_value($expected->[$_], $value->[$_]) }
      0 .. $expected->$#*;
  }
  my $typed = typed_attribute($value);
  return !!0 if $typed->{type} eq 'array';
  my $wanted
    = ref $expected eq 'Regexp'
    ? { type => 'string' }
    : typed_attribute($expected);
  return !!0 if $wanted->{type} ne $typed->{type};
  return _matches_text($expected, $typed->{value})
    if $wanted->{type} eq 'string';
  return "$wanted->{value}" eq "$typed->{value}";
}

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::IgnoreSpans - Internal: matches spans against ignore_spans

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<is_ignored_span(\@patterns, $name, \%attributes)> tells whether the
option L<Sentry::SDK/"ignore_spans"> matches a span before it starts.

=cut
