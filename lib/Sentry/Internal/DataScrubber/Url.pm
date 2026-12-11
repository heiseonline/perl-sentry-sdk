package Sentry::Internal::DataScrubber::Url;
use Sentry::Internal::Base;

use Exporter                              qw(import);
use Sentry::Internal::DataScrubber::Names qw(is_oauth_flow);
use Sentry::Internal::Parameterize
  qw(is_mail_address parameterize_segment without_mail_addresses);
use Sentry::Internal::URL ();

our @EXPORT_OK = qw(FILTERED);

# What replaces a credential
use constant FILTERED => '[Filtered]';

# Removes credentials (user:password@) and the fragment and filters sensitive
# query parameters. Servers never receive fragments, but they may hold tokens
# (OAuth implicit flow). Unchanged pairs keep their escaping; the placeholder
# stays unescaped, as Sentry's own scrubber replaces a whole value holding
# an escaped one (e.g. the Referer header). Without send_default_pii, mail
# addresses in the path become "*" (e.g. /users/jane@example.com).
sub url ($scrubber, $url) {
  my $parsed = Sentry::Internal::URL->parse($url);
  return $parsed->clone(
    userinfo => undef,
    path     => _path($scrubber, $parsed->path, \&without_mail_addresses),
    query    => query($scrubber, $parsed),
    fragment => undef
  )->to_string;
}

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#urls:
# an outgoing request's URL as recorded (a Sentry::Internal::URL), its query and
# fragment filtered, without user info. Without send_default_pii, path
# segments that look like tokens or mail addresses become "*", like the
# parts of keys: a password reset link carries its token in the path.
# Numbers stay, they are rather versions of APIs (/v3/, /3/) or ids of
# records. The values of query and fragment come only with
# send_default_pii, as in the events of failed requests (see event_query).
sub outgoing_url ($scrubber, $url) {
  my $parsed = Sentry::Internal::URL->parse($url);
  my $query  = $scrubber->send_default_pii ? \&query : \&_names_of_query;
  return $parsed->clone(
    userinfo => undef,
    path     => _path($scrubber, $parsed->path, \&_token_masked),
    query    => $query->($scrubber, $parsed),
    fragment => _fragment($scrubber, $parsed->fragment, $query),
  );
}

# $path with $masked applied to each segment, without send_default_pii
sub _path ($scrubber, $path, $masked) {
  return $path if !defined $path || $scrubber->send_default_pii;
  return join '/', map { $masked->($_) } split m{/}, $path, -1;
}

sub _token_masked ($segment) {
  return parameterize_segment($segment,
    sub ($part) { $part =~ /\A[0-9]+(?:\.[a-z][a-z0-9]{0,4})?\z/ });
}

# The query of a request in an event the SDK captures itself (e.g. of a
# failed HTTP request): its values only with send_default_pii, as the names
# alone say what the request was about
sub event_query ($scrubber, $query) {
  return $query if !defined $query || $scrubber->send_default_pii;
  return _names_of_query($scrubber,
    Sentry::Internal::URL->new(query => $query));
}

# The query of a parsed URL with every value filtered. A part without
# name ("?3f9a...") is a value, often a token or a signature.
sub _names_of_query ($, $parsed) {
  return $parsed->map_query_pairs(
    sub ($pair, $) {
         !length $pair          ? $pair
        : index($pair, '=') < 0 ? FILTERED
        :                         ($pair =~ s/=.*//sr) . '=' . FILTERED;
    }
  );
}

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#urls:
# the pairs of a fragment filtered like those of a query, those after its
# first "?" if it has one (a hash route, e.g. "#/callback?token=..."); an
# anchor or route stays
sub fragment ($scrubber, $fragment) {
  return _fragment($scrubber, $fragment, \&query);
}

# $query: the filter of the pairs, as of a query
sub _fragment ($scrubber, $fragment, $query) {
  return undef if !defined $fragment;
  my ($route, $pairs) = $fragment =~ /\A([^?]*\?)(.*)\z/s;
  ($route, $pairs) = ('', $fragment) if !defined $route;
  return $fragment if index($pairs, '=') < 0;
  return $route
    . $query->($scrubber, Sentry::Internal::URL->new(query => $pairs));
}

# The query of a parsed URL, sensitive parameters filtered
sub query ($scrubber, $parsed) {
  my %names = map { ($_ => 1) } $parsed->query_names;
  return $parsed->map_query_pairs(
    _query_pair($scrubber, is_oauth_flow(\%names)));
}

# Without send_default_pii, a value that is a mail address is filtered
# whatever its name: personal data
sub _query_pair ($scrubber, $oauth_code) {
  my $pii = $scrubber->send_default_pii;
  return sub ($pair, $name) {
    my ($value) = $pair =~ /=(.*)\z/s;
    return $pair
      if !_is_sensitive_param($scrubber, $name, $oauth_code)
      && ($pii || !defined $value || !is_mail_address($value));
    return ($pair =~ s/=.*//sr) . '=' . FILTERED;
  };
}

# A parameter may be sensitive by the others: the code of an OAuth flow
sub _is_sensitive_param ($scrubber, $name, $oauth_code) {
  return $scrubber->is_sensitive_http($name)
    || ($oauth_code && $name eq 'code');
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::DataScrubber::Url - Internal: credentials in URLs

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::DataScrubber> does to URLs, queries and fragments: user info
removed, sensitive parameters filtered, path tokens of outgoing requests
masked. The scrubber passed in decides which names are sensitive and
whether personal data may be sent.

=head1 FUNCTIONS

=head2 url, outgoing_url, event_query, fragment

See the methods of that name of L<Sentry::DataScrubber>.

=head2 query

The query of a L<Sentry::Internal::URL> with sensitive parameters
filtered.

=head2 FILTERED

C<[Filtered]>, what replaces a credential.

=cut
