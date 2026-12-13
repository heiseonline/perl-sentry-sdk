package Sentry::Internal::DataScrubber::Names;
use Sentry::Internal::Base;

use Exporter qw(import);
use Hash::Util qw(lock_hashref_recurse);
use List::Util qw(any);

our @EXPORT_OK = qw(
  is_credential is_oauth_flow is_personal_key is_spec_denylisted squashed words
);

# Matched against the name in lower case without separators, so that
# "PassWord", "pass_word" and "AWSAccessKeyId" are recognized. Also inside
# words ("accesstoken", "password2"): leaking a credential is worse than
# filtering "secretary". Credentials are always filtered, whatever
# send_default_pii says.
use constant _SENSITIVE_SUBSTRINGS => qr/
    password|passwd|passphrase|passcode|passwort|kennwort|bindpw|dbpass|dbpw
  | secret|token|credential|bearer|csrf|xsrf|sessid|sessionid|sessionkey
  | (?:access|api|auth|client|encryption|license|private|signing|ssh
    |subscription)key|privkey
  | oauthverifier|codeverifier|clientassertion|saml(?:request|response|art)
  | wpnonce|cardnumber|ccnumber
  # Session and login cookies: Shibboleth, oauth2-proxy, Spring and others,
  # ASP.NET, CAS
  | (?:session|auth|login|sso)cookie|cookiejar
  | shibsession|oauth2proxy|rememberme|aspnetcore(?:identity|cookies)
  | aspxauth|castgc
  # Connection strings, which hold the password
  | (?:database|db|redis|mongo|mongodb|amqp|rabbitmq|postgres|postgresql|pg
    |mysql|mariadb|broker|webhook)ur[il]
/x;

# Matched against the words of a name, joined and enclosed by "_" (see
# words), so that e.g. "author" or "session_count" are not mistaken for
# credentials
use constant _SENSITIVE_WORDS => qr/
    _(?:auth|authentication|authorization|dsn|jwt|otp|totp|hotp|pass|pin|pw
    |pwd|hmac|cvv|cvc|iban|ssn)_
  | _conn(?:ection)?_?str(?:ing)?_
  # Too generic in other positions: "session_count", "signature_version",
  # "pem_file". A number may follow: "X-Hub-Signature-256".
  | _(?:session|sid|signature|sig|nonce|pem|ticket|tkt)_(?:[0-9]+_)?\z
  # Cookies hold session ids and login tokens, as the Cookie header does,
  # whatever follows ("cookie_data", "cookie2"), unless it is a setting
  # or about consent ("cookie_domain", "cookie_name", "cookies_enabled",
  # "cookie2_path")
  | _cookies?(?>(?:_[0-9]+)?)_(?!(?:names?|domain|path|lifetime|ttl
    |expires|expiry|max_age|secure|http_only|httponly|same_site|samesite
    |consent|enabled|disabled|count|policy|banner|notice|prefix|options
    |settings|config)_)
  # Only on their own: API keys in URLs ("sort_key" is no credential), the
  # session cookie of Symfony
  | \A_(?:key|symfony)_\z
  # Its login cookies, not "logged_in" flags
  | \A_wordpress_(?:logged_in|sec)_
/x;

# The sensitive denylist of the spec for the names of HTTP data (headers,
# cookies, query and body parameters), matched anywhere in the name and in
# any case, as it demands: "author" and "keyword" too. Not for other data,
# e.g. variables, where words like "keys" are common.
# https://develop.sentry.dev/sdk/foundations/client/data-collection/#sensitive-denylist
use constant _SPEC_DENYLIST => qr/
    auth|token|secret|password|passwd|pwd|key|jwt|bearer|sso|saml|csrf|xsrf
  | credentials|session|sid|identity
/xi;

# "code" is a credential in OAuth flows only: the authorization code, sent
# with these to the redirect URI or the token endpoint
use constant _OAUTH_FLOW_NAMES => qw(
  state session_state redirect_uri grant_type code_verifier client_id
);

# Keys of personal data, filtered in the application's event data without
# send_default_pii, besides the headers
use constant _PERSONAL_KEYS => lock_hashref_recurse({
  map { ($_ => true) } qw(ipaddress remoteaddr),
});

# "X-Api-Key", "HTTP_X_API_KEY" and "xApiKey" all become "_x_api_key_".
# Digits after letters begin a word of their own: "pass2" as "pass_2".
sub words($name) {
  my $words =
    $name =~
    s/([[:lower:][:digit:]])([[:upper:]])/$1_$2/gr =~
    s/([[:upper:]]+)([[:upper:]][[:lower:]])/$1_$2/gr =~
    s/([[:alpha:]])([[:digit:]])/$1_$2/gr;
  return (
    '_' .
    join('_', grep { length } split /[^[:alnum:]]+/, lc $words) .
    '_'
  );
}

# The name in the notation of _SENSITIVE_SUBSTRINGS: lower case, no
# separators
sub squashed($name) {
  return words($name) =~ tr/_//dr;
}

# Credentials are always filtered, whatever send_default_pii says
sub is_credential($name) {
  my $words = words($name);
  return (
    $words =~ tr/_//dr =~ _SENSITIVE_SUBSTRINGS ||
    $words =~ _SENSITIVE_WORDS
  );
}

sub is_spec_denylisted($name) {
  return $name =~ _SPEC_DENYLIST;
}

sub is_personal_key($name) {
  return exists _PERSONAL_KEYS->{squashed($name)};
}

# Whether the names (keys of the hash) are those of an OAuth flow's
# authorization code
sub is_oauth_flow($names) {
  return exists $names->{code} && any { exists $names->{$_} } _OAUTH_FLOW_NAMES;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::DataScrubber::Names - Internal: which names are sensitive

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The rules
of L<Sentry::DataScrubber> for names: credentials in any notation, the
spec's denylist for HTTP data, personal keys and the names of an OAuth
flow.

=head1 FUNCTIONS

=head2 words, squashed

C<X-Api-Key>, C<HTTP_X_API_KEY> and C<xApiKey> as C<_x_api_key_>, and
without separators.

=head2 is_credential

Whether a name is that of a credential.

=head2 is_spec_denylisted

Whether a name of HTTP data is on the spec's sensitive denylist.

=head2 is_personal_key

Whether a key of event data names personal data.

=head2 is_oauth_flow

Whether the names (keys of a hash) are those of an OAuth flow, whose
C<code> is a credential.

=cut
