package Sentry::Internal::Tracing::LegacyInsightsAttributes;
use Sentry::Internal::Base;

use Exporter                         qw(import);
use Sentry::Instrumentation::Db::Sql qw(sql_tables);

our @EXPORT_OK = qw(legacy_insights_attributes);

# Attributes Sentry derives itself during ingestion, sent by the SDK because
# that derivation does not reach the Insights pages for spans sent as span
# v2 (Relay's write_legacy_attributes in relay-event-normalization's
# eap/mod.rs):
#
# - sentry.status_code (span.status_code: Outbound API Requests, response
#   codes). Relay copies http.response.status_code as it is, an integer as
#   https://develop.sentry.dev/sdk/telemetry/spans/ and the conventions ask
#   for; Sentry reads it as string (src/sentry/search/eap/spans/attributes.py,
#   http_response_rate in formulas.py), so it finds none. Remove once Sentry
#   reads sentry.status_code as integer, as the conventions type it.
# - sentry.domain of database spans (span.domain: the Table of the Queries
#   insight). Relay maps server.address to it before db.collection.name
#   (which it derives from the tables of the query), so every query shows
#   the host. Remove once Relay prefers the tables for database spans.
#
# Relay keeps attributes the SDK sent. Derived from the span as sent (after
# before_send_span), as Sentry would.

# Its query is no SQL: its collection names what it reads
my %NOT_SQL = map { ($_ => 1) } qw(mongodb elasticsearch redis ldap);

# The attributes of a span to add (where missing) for its $attributes
sub legacy_insights_attributes ($attributes) {
  my $status_code = $attributes->{'http.response.status_code'};
  my $domain      = _db_domain($attributes);
  return (
    defined $status_code ? ('sentry.status_code' => "$status_code") : (),
    defined $domain      ? ('sentry.domain'      => $domain)        : (),
  );
}

# As Relay's span pipeline derives it (sql_tables_from_query, then
# db.collection.name): the tables of SQL queries, else the collection,
# between commas, e.g. ",customers,orders,"
sub _db_domain ($attributes) {
  my $system = $attributes->{'db.system.name'} // return undef;
  my ($collection, $query)
    = $attributes->@{qw(db.collection.name db.query.text)};
  if (!$NOT_SQL{$system}) {
    my $tables = defined $query ? sql_tables($query, $system) : [];
    return _between_commas(join ',', $tables->@*) if $tables->@*;
    $collection = lc $collection                  if defined $collection;
  }
  return
    defined $collection
    && length $collection ? _between_commas($collection) : undef;
}

sub _between_commas ($names) {
  return ($names =~ /\A,/ ? '' : ',') . $names . ($names =~ /,\z/ ? '' : ',');
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::LegacyInsightsAttributes - Internal: attributes Sentry's Insights pages read

=head1 DESCRIPTION

Internal to L<Sentry::Internal::Client::Spans>. Not meant to be used directly.

=head1 FUNCTIONS

=head2 legacy_insights_attributes

  my %attributes = legacy_insights_attributes($span->{attributes});

The attributes Sentry derives during ingestion for its Insights pages but
cannot read for spans sent as span v2: C<sentry.status_code> (the
C<http.response.status_code> as string) and, for database spans,
C<sentry.domain> (the C<db.collection.name> or the tables of the SQL
query between commas, e.g. C<,customers,orders,>).

=cut
