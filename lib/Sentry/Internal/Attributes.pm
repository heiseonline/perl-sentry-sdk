package Sentry::Internal::Attributes;
use Sentry::Internal::Base;

use B                      ();
use Exporter               qw(import);
use List::Util             qw(all);
use overload               ();
use Scalar::Util           qw(blessed);
use Sentry::Internal::JSON qw(encode_json false true);
use Sentry::Internal::Try  qw(try_catch);
use Sentry::Internal::URL  ();

our @EXPORT_OK = qw(header_attributes is_reserved request_attributes user_agent
  typed_attribute typed_attributes);

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/
# Perl does not tell 42 from "42" by type, but by how the value was made:
# a string (also of digits) is a string, a number a number, whatever the
# JSON encoder in use would make of it. Perls before 5.36 also take a
# number that was interpolated into a string for a string.

# The attributes as the protocol sends them: { value => ..., type => ... },
# with the unit of a value given with one. Empty values (undef, '', [])
# are left out, as the spec demands:
# https://develop.sentry.dev/sdk/telemetry/spans/#attribute-conventions
sub typed_attributes ($attributes) {
  return { map { ($_ => typed_attribute($attributes->{$_})) }
    grep { !_is_empty(_value_of($attributes->{$_})) } keys $attributes->%* };
}

# A hash of just value and unit (or value alone) is a value with its unit:
# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#setting-attributes
sub _has_unit ($value) {
  return !!0 if ref $value ne 'HASH' || !exists $value->{value};
  my @others = grep { $_ ne 'value' && $_ ne 'unit' } keys $value->%*;
  return !@others;
}

sub _value_of ($value) {
  return _has_unit($value) ? $value->{value} : $value;
}

sub _is_empty ($value) {
  return
       !defined $value
    || (ref $value eq 'ARRAY' && !$value->@*)
    || (!ref $value && $value eq '');
}

# What the SDK owns of the protocol, which the attributes of scopes do not
# replace: the SDK, the segment of a span, the order of metrics. The scope
# precedence is over the default attributes, not over these.
use constant _RESERVED =>
  qr/\Asentry\.(?:sdk\.|segment\.|trace_lifecycle\z|timestamp\.sequence\z)/;

sub is_reserved ($key) {
  return $key =~ _RESERVED;
}

# https://develop.sentry.dev/sdk/telemetry/spans/#http-headers: lowercase
# names, lists of strings. Returns the pairs; headers without value are
# left out.
sub header_attributes ($headers) {
  return
    map { ("http.request.header.\L$_" => _strings($headers->{$_})) }
    grep { defined $headers->{$_} } keys $headers->%*;
}

# Of the data of a request, as events have it
sub user_agent ($request) {
  return undef if ref $request ne 'HASH' || ref $request->{headers} ne 'HASH';
  my $agent = $request->{headers}{'User-Agent'};
  return ref $agent eq 'ARRAY' ? $agent->[0] : $agent;
}

# The request of an event (url, method, query_string, headers), scrubbed
# already, as attributes of the span serving it
# (https://develop.sentry.dev/sdk/telemetry/spans/#attribute-conventions).
# Returns them without empty values.
sub request_attributes ($request) {
  return {} if ref $request ne 'HASH';
  my $headers = ref $request->{headers} eq 'HASH' ? $request->{headers} : {};
  my $url
    = defined $request->{url}
    ? Sentry::Internal::URL->parse("$request->{url}")
    : undef;
  my %attributes = (
    'url.full'            => $request->{url},
    'url.path'            => $url && $url->path,
    'url.scheme'          => $url && $url->scheme,
    'url.query'           => _query($request->{query_string}),
    'http.request.method' => $request->{method},
    'user_agent.original' => user_agent($request),
    header_attributes($headers),
  );
  return { map { ($_ => $attributes{$_}) }
    grep { !_is_empty($attributes{$_}) } keys %attributes };
}

# As the scrubber leaves it: text, or pairs
sub _query ($query) {
  return undef    if !defined $query;
  return "$query" if !ref $query;
  return join '&', map {"$_=$query->{$_}"} sort keys $query->%*
    if ref $query eq 'HASH';
  return join '&', map {
    ref $_ eq 'ARRAY'
      ? join('=', map { $_ // '' } $_->@*)
      : $_
  } $query->@*;
}

sub _strings ($value) {
  return [map {"$_"} ref $value eq 'ARRAY' ? $value->@* : $value];
}

sub typed_attribute ($value) {
  if (_has_unit($value)) {
    my $unit = $value->{unit};
    return {
      typed_attribute($value->{value})->%*,
      defined $unit ? (unit => "$unit") : (),
    };
  }
  my $type = _type($value);
  return { value => _value($value, $type), type => $type } if defined $type;

  # Homogeneous lists of scalars; anything else as text, as it would show
  # in a message
  if (ref $value eq 'ARRAY') {
    my @types = map { _type($_) // '' } $value->@*;
    return {
      value => [map { _value($_, $types[0]) } $value->@*],
      type  => 'array'
      }
      if all { $_ ne '' && $_ eq $types[0] } @types;
    return { value => encode_json($value), type => 'string' };
  }
  return { value => encode_json($value), type => 'string' }
    if ref $value eq 'HASH';
  return { value => _string($value), type => 'string' };
}

# Native booleans (Perl 5.36 on): B tells from Perl 5.38 on; Perl 5.36
# (e.g. of Debian 12) has only the experimental builtin::is_bool.
# "experimental" holds its warnings category and is known to older Perls,
# which never call it.
use constant {
  _B_KNOWS_BOOLEANS => !!B::SV->can('IsBOOL'),
  _HAS_BUILTIN_BOOL => defined &builtin::is_bool,
};

sub _is_builtin_bool ($value) {
  no warnings 'experimental';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return builtin::is_bool($value);
}

# The type of a plain value or boolean, undef for others. Booleans are
# those of the JSON of events (JSON booleans, references to scalars) and
# Perl's own. Integers beyond the signed 64 bits of the protocol and
# infinity or NaN are text. Every attribute of every span and log is typed:
# one look at the scalar.
sub _type ($value) {
  if (ref $value) {
    return ref $value eq 'SCALAR'
      || (blessed $value && $value->isa('JSON::PP::Boolean'))
      ? 'boolean'
      : undef;
  }
  return undef if !defined $value;

  my $sv = B::svref_2object(\$value);
  my $native
    = _B_KNOWS_BOOLEANS
    ? $sv->IsBOOL
    : (_HAS_BUILTIN_BOOL && _is_builtin_bool($value));
  return 'boolean' if $native;
  my $flags = $sv->FLAGS;
  return 'string'  if $flags & (B::SVf_POK | B::SVf_IVisUV);
  return 'double'  if $flags & B::SVf_NOK && $value - $value == 0;
  return 'integer' if $flags & B::SVf_IOK && !($flags & B::SVf_NOK);
  return 'string';
}

# The value in a form every JSON encoder writes as that type
sub _value ($value, $type) {
  return (ref $value eq 'SCALAR' ? $$value : $value) ? true : false
    if $type eq 'boolean';
  return 0+ $value if $type eq 'integer' || $type eq 'double';
  return "$value";
}

# An overloaded stringification may die
sub _string ($object) {
  return try_catch(sub {"$object"}, sub ($) { overload::StrVal($object) });
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Attributes - Internal: typed attributes of logs, metrics and spans

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Turns
plain attribute values (C<typed_attributes>, one by C<typed_attribute>) into the
L<typed attributes|https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/>
of logs, metrics and spans: strings, integers, doubles, booleans (JSON
booleans and references to scalars, as in events) and lists of one of
them, a hash of C<value> and C<unit> as the value with its unit. A value
is typed by how it was made (a string or a number), not by what it looks
like; other data is sent as text. Empty values (C<undef>, C<''>, C<[]>)
are left out. C<header_attributes> names HTTP
headers as span attributes, C<request_attributes> the request of an event.

=cut
