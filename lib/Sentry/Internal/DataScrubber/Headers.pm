package Sentry::Internal::DataScrubber::Headers;
use Sentry::Internal::Base;

use Exporter qw(import);
use Hash::Util qw(lock_hashref_recurse);

our @EXPORT_OK = qw(
  env_names header_name is_cookie_header is_pii_header is_url_header
);

# Personal data (who is the user), only sent with send_default_pii: the
# client's address as proxies and CDNs pass it on, and the identity that
# authenticating proxies (oauth2-proxy, load balancers and gateways of
# cloud providers, Apache) pass on, client certificates included
use constant _PII_HEADERS => lock_hashref_recurse({
  map { ($_ => true) }
    qw(
      cf-connecting-ip cf-connecting-ipv6 client-ip fastly-client-ip
      fly-client-ip forwarded forwarded-for true-client-ip x-appengine-user-ip
      x-azure-clientip x-client-ip x-cluster-client-ip x-envoy-external-address
      x-forwarded x-forwarded-for x-original-forwarded-for x-proxyuser-ip
      x-real-ip
    ),
    qw(
      remote-user x-remote-user x-forwarded-user x-forwarded-email
      x-forwarded-preferred-username x-amzn-oidc-identity x-amzn-oidc-data
      x-ms-client-principal x-ms-client-principal-name x-ms-client-principal-id
      x-goog-authenticated-user-email x-goog-authenticated-user-id x-userinfo
      x-ssl-client-cert x-ssl-client-s-dn x-ssl-client-dn x-client-cert
      x-forwarded-client-cert x-arr-clientcert x-amzn-mtls-clientcert
      x-amzn-mtls-clientcert-leaf x-amzn-mtls-clientcert-subject
      x-amzn-mtls-clientcert-issuer x-amzn-mtls-clientcert-serial-number
      x-forwarded-groups cf-access-authenticated-user-email
    ),
});
# Always filtered, also with send_default_pii: they hold all cookies at
# once, the request's cookies are sent apart, scrubbed by name
# Spec: foundations/client/data-collection/#cookies-and-url-query-params
use constant _COOKIE_HEADERS => lock_hashref_recurse({
  map { $_ => true } qw(cookie set-cookie),
});

# Their query strings may carry credentials, like the request URL itself
use constant _URL_HEADERS => lock_hashref_recurse({
  map { $_ => true } qw(
    origin referer x-original-url x-rewrite-url x-original-uri x-forwarded-uri
    x-forwarded-url
  ),
});

# Sentry's convention for request.env; REMOTE_ADDR identifies the user
use constant _ENV_ALLOWLIST => qw(SERVER_NAME SERVER_PORT);
use constant _PII_ENV_ALLOWLIST => qw(REMOTE_ADDR);

# Accepts header names in HTTP (Content-Type) and CGI (HTTP_CONTENT_TYPE)
# form
sub header_name($name) {
  return lc($name =~ s/\AHTTP_//ir) =~ tr/_/-/r;
}

# Of a name in the form of header_name
sub is_cookie_header($name) {
  return exists _COOKIE_HEADERS->{$name};
}
sub is_pii_header($name) {
  return exists _PII_HEADERS->{$name};
}
sub is_url_header($name) {
  return exists _URL_HEADERS->{$name};
}

# The variables of request.env sent
sub env_names($pii) {
  return (_ENV_ALLOWLIST, $pii ? _PII_ENV_ALLOWLIST : ());
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::DataScrubber::Headers - Internal: headers of personal data

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
headers L<Sentry::DataScrubber> treats apart: those holding all cookies,
those of personal data (the client's address, the identity of
authenticating proxies) and those holding URLs; and the variables of
C<request.env> that are sent.

=head1 FUNCTIONS

=head2 header_name

A header name in lower case with C<->, from its HTTP or CGI form.

=head2 is_cookie_header, is_pii_header, is_url_header

Whether a name in the form of L</header_name> is that of a header holding
all cookies, personal data or a URL.

=head2 env_names

The names of the environment variables sent, those of personal data with
a true argument.

=cut
