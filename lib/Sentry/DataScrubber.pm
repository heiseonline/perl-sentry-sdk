package Sentry::DataScrubber;
use Sentry::Base -base;

use Hash::Util            qw(lock_hashref_recurse);
use Hash::Util::FieldHash qw(fieldhash);
use List::Util            qw(all any);
use MIME::Base64          qw(decode_base64);
use Scalar::Util          qw(looks_like_number refaddr);
use Sentry::JSON          qw(decode_json encode_json);
use Sentry::Scope         ();
use Sentry::URL           ();
use Sentry::Try           qw(try_catch);
use Sentry::Util          qw(parameterize_key trim);

use constant _FILTERED => '[Filtered]';

# How Sentry::Normalizer and the local variables end a cut list
use constant _CUT => '[MaxProperties ~]';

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
  | shibsession|oauth2proxy|rememberme|aspnetcore(?:identity|cookies)
  | aspxauth|castgc
  # Connection strings, which hold the password
  | (?:database|db|redis|mongo|mongodb|amqp|rabbitmq|postgres|postgresql|pg
    |mysql|mariadb|broker|webhook)ur[il]
/x;

# Matched against the words of a name, joined and enclosed by "_" (see
# _words), so that e.g. "author" or "session_count" are not mistaken for
# credentials
use constant _SENSITIVE_WORDS => qr/
    _(?:auth|authentication|authorization|dsn|jwt|otp|totp|hotp|pass|pin|pw
    |pwd|hmac|cvv|cvv2|cvc|cvc2|iban|ssn)_
  | _conn(?:ection)?_?str(?:ing)?_
  # Too generic in other positions: "session_count", "signature_version",
  # "pem_file". A number may follow: "X-Hub-Signature-256".
  | _(?:session|sid|signature|sig|nonce|pem|ticket|tkt)_(?:[0-9]+_)?\z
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
use constant _OAUTH_FLOW_NAMES =>
  qw(state session_state redirect_uri grant_type code_verifier client_id);

# Personal data (who is the user), only sent with send_default_pii: the
# client's address as proxies and CDNs pass it on, and the identity that
# authenticating proxies (oauth2-proxy, load balancers and gateways of
# cloud providers, Apache) pass on, client certificates included
use constant _PII_HEADERS => lock_hashref_recurse({
  map { ($_ => 1) }
    qw(cf-connecting-ip cf-connecting-ipv6 client-ip fastly-client-ip
    fly-client-ip forwarded forwarded-for true-client-ip x-appengine-user-ip
    x-azure-clientip x-client-ip x-cluster-client-ip x-envoy-external-address
    x-forwarded x-forwarded-for x-original-forwarded-for x-proxyuser-ip
    x-real-ip), qw(remote-user x-remote-user x-forwarded-user x-forwarded-email
    x-forwarded-preferred-username x-amzn-oidc-identity x-amzn-oidc-data
    x-ms-client-principal x-ms-client-principal-name x-ms-client-principal-id
    x-goog-authenticated-user-email x-goog-authenticated-user-id x-userinfo
    x-ssl-client-cert x-ssl-client-s-dn x-ssl-client-dn x-client-cert
    x-forwarded-client-cert x-arr-clientcert x-amzn-mtls-clientcert
    x-amzn-mtls-clientcert-leaf x-amzn-mtls-clientcert-subject
    x-amzn-mtls-clientcert-issuer x-amzn-mtls-clientcert-serial-number
    x-forwarded-groups cf-access-authenticated-user-email)
});
# Always filtered, also with send_default_pii, as in sentry-python: they
# hold all cookies at once, the request's cookies are sent apart, scrubbed
# by name
use constant _COOKIE_HEADERS =>
  lock_hashref_recurse({ map { $_ => 1 } qw(cookie set-cookie) });

# Their query strings may carry credentials, like the request URL itself
use constant _URL_HEADERS => lock_hashref_recurse({
  map { $_ => 1 }
    qw(origin referer x-original-url x-rewrite-url x-original-uri
    x-forwarded-uri x-forwarded-url)
});

# Sentry's convention for request.env; REMOTE_ADDR identifies the user
use constant _ENV_ALLOWLIST     => qw(SERVER_NAME SERVER_PORT);
use constant _PII_ENV_ALLOWLIST => qw(REMOTE_ADDR);

use constant _MAX_BODY_SIZE =>
  lock_hashref_recurse({ never => 0, small => 1_000, medium => 10_000 });

has denylist              => sub { [] };
has pii_denylist          => sub { [] };
has send_default_pii      => 0;
has max_request_body_size => 'medium';

sub from_current_client ($package, @sensitive_names) {
  return $package->_of_options(Sentry::Scope->get_client->get_options,
    @sensitive_names);
}

# What scrubs events under these options: the option event_scrubber (false
# scrubs nothing), or one configured by them
sub in_effect ($package, $options, @sensitive_names) {
  return $options->{event_scrubber}
    // $package->_of_options($options, @sensitive_names);
}

# Asked for per event, log and command of instrumented clients (e.g.
# Redis): one per client's options and sensitive names. Options never
# change; forgotten with them.
fieldhash my %Of_options;

sub _of_options ($package, $options, @sensitive_names) {
  return $Of_options{$options}{ join "\0", @sensitive_names }
    //= $package->from_options($options, @sensitive_names);
}

sub from_options ($package, $options, @sensitive_names) {
  return $package->new(
    denylist => [($options->{denylist} // [])->@*, @sensitive_names],
    pii_denylist          => $options->{pii_denylist}          // [],
    send_default_pii      => $options->{send_default_pii}      // 0,
    max_request_body_size => $options->{max_request_body_size} // 'medium',
  );
}

# Strings in the notation is_sensitive compares them in. Personal data is
# sensitive only without send_default_pii.
has _denylist => sub ($self) { [
  map { ref $_ eq 'Regexp' ? $_ : _words($_) =~ tr/_//dr }
    $self->denylist->@*,
  $self->send_default_pii ? () : $self->pii_denylist->@*
] };

# Event scrubbing asks for the same few names over and over. Kept with the
# client: names made of data (ids as keys) must not pile up.
use constant _MAX_REMEMBERED_NAMES => 1000;

sub is_sensitive ($self, $name) {
  my $known = $self->{_sensitive} //= {};
  %$known = () if keys %$known >= _MAX_REMEMBERED_NAMES;
  return $known->{$name} //= $self->_is_sensitive($name);
}

sub _is_sensitive ($self, $name) {
  my $words    = _words($name);
  my $squashed = $words =~ tr/_//dr;

  return 1 if $squashed =~ _SENSITIVE_SUBSTRINGS || $words =~ _SENSITIVE_WORDS;
  return (any { ref $_ ? $name =~ $_ : $_ eq $squashed } $self->_denylist->@*)
    ? 1
    : 0;
}

sub is_sensitive_http ($self, $name) {
  return $self->is_sensitive($name) || $name =~ _SPEC_DENYLIST;
}

# Keys of personal data, filtered in the application's event data without
# send_default_pii, besides the headers: those of sentry-python's
# DEFAULT_PII_DENYLIST
use constant _PERSONAL_KEYS =>
  lock_hashref_recurse({ map { ($_ => 1) } qw(ipaddress remoteaddr) });

# What a key of event data is named like. Scrubbing asks for the same few
# keys over and over, like is_sensitive.
use constant {
  _PLAIN_KEY      => 0,
  _SENSITIVE_KEY  => 1,
  _COOKIE_KEY     => 2,
  _PII_HEADER_KEY => 3,
  _URL_HEADER_KEY => 4,
  _PERSONAL_KEY   => 5,
};

# In the application's event data, keys named like headers are scrubbed
# like them, e.g. the Cookie header in a copy of the environment
sub _event_value ($self, $name, $value) {
  my $kind = $self->_key_kind($name);
  return ()        if $kind == _PLAIN_KEY;
  return _FILTERED if $kind == _SENSITIVE_KEY;

  my $pii = $self->send_default_pii;
  return _FILTERED if $kind == _COOKIE_KEY;
  if ($kind == _PII_HEADER_KEY || $kind == _URL_HEADER_KEY) {
    return $self->_header_value(_header_name($name), $value) if !ref $value;
    return $pii || $kind == _URL_HEADER_KEY ? () : _FILTERED;
  }
  return $pii ? () : _FILTERED;
}

# Like is_sensitive's answers, inlined there: they are asked for every key
sub _key_kind ($self, $name) {
  my $known = $self->{_key_kinds} //= {};
  %$known = () if keys %$known >= _MAX_REMEMBERED_NAMES;
  return $known->{$name} //= $self->_kind_of_key($name);
}

sub _kind_of_key ($self, $name) {
  return _SENSITIVE_KEY if $self->is_sensitive($name);
  my $header = _header_name($name);
  return _COOKIE_KEY     if exists _COOKIE_HEADERS->{$header};
  return _PII_HEADER_KEY if exists _PII_HEADERS->{$header};
  return _URL_HEADER_KEY if exists _URL_HEADERS->{$header};
  return _PERSONAL_KEY if exists _PERSONAL_KEYS->{ _words($name) =~ tr/_//dr };
  return _PLAIN_KEY;
}

# "X-Api-Key", "HTTP_X_API_KEY" and "xApiKey" all become "_x_api_key_"
sub _words ($name) {
  my $words = $name =~ s/([[:lower:][:digit:]])([[:upper:]])/$1_$2/gr
    =~ s/([[:upper:]]+)([[:upper:]][[:lower:]])/$1_$2/gr;
  return '_' . join('_', grep {length} split /[^[:alnum:]]+/, lc $words) . '_';
}

# Accepts header names in HTTP (Content-Type) and CGI (HTTP_CONTENT_TYPE) form
sub headers ($self, $headers) {
  return {
    map { ($_ => $self->_header_value(_header_name($_), $headers->{$_})) }
      keys $headers->%* };
}

sub _header_name ($name) {
  return lc($name =~ s/\AHTTP_//ir) =~ tr/_/-/r;
}

# Repeated headers may come as list
sub _header_value ($self, $name, $value) {
  return [map { $self->_header_value($name, $_) } $value->@*]
    if ref $value eq 'ARRAY';
  return $value if !defined $value;
  return _FILTERED
    if $self->is_sensitive_http($name) || exists _COOKIE_HEADERS->{$name};

  return _FILTERED if exists _PII_HEADERS->{$name} && !$self->send_default_pii;
  return $self->url($value) if exists _URL_HEADERS->{$name};
  return $self->text($value);
}

# Filters the values of sensitive cookies, like cookies() does. A value
# ends at the next ";" only: browsers send commas in values. Commas may also
# separate cookies (Mojo::Headers->to_hash joins repeated headers with them),
# so from a sensitive name after a comma on, the rest up to the next ";" is
# filtered as well. split and index, not a regex: a lazy name followed by
# optional spaces backtracks quadratically on attacker data.
sub _cookie_header ($self, $value) {
  return join ';', map { $self->_cookie_segment($_) } split /;/, $value, -1;
}

# A segment, or the first part of one, without "=" (or with an empty name)
# is a nameless cookie: the token is its value, which no name tells to be
# harmless. Parts after
# a comma without "=" belong to the value before.
sub _cookie_segment ($self, $segment) {
  my @kept;
  for my $part (split /,/, $segment, -1) {
    my $equals = index $part, '=';
    if ($equals < 0 && !@kept && $part =~ /\S/) {
      push @kept, ($part =~ /\A(\s*)/)[0] . _FILTERED;
      next;
    }
    my $name = $equals >= 0 ? trim(substr $part, 0, $equals) : undef;
    if (defined $name && ($name eq '' || $self->is_sensitive_http($name))) {
      my ($spaces) = substr($part, $equals + 1) =~ /\A(\s*)/;
      return join ',', @kept,
        substr($part, 0, $equals + 1) . $spaces . _FILTERED;
    }
    push @kept, $part;
  }
  return join ',', @kept;
}

# Nameless cookies come under the empty name
sub cookies ($self, $cookies) {
  return undef unless $self->send_default_pii;
  return $self->_scrub($cookies, $self->_cookie_value);
}

sub _cookie_value ($self) {
  return sub ($name, $) {
    $name eq '' || $self->is_sensitive_http($name) ? _FILTERED : ();
  };
}

sub env ($self, $env) {
  my @names
    = (_ENV_ALLOWLIST, $self->send_default_pii ? _PII_ENV_ALLOWLIST : ());
  return { map { ($_ => $env->{$_}) } grep { defined $env->{$_} } @names };
}

# Any data, by the names in it: not the names of HTTP data
sub data ($self, $data) {
  return $self->_scrub($data);
}

# Query string or form parameters, possibly nested (JSON)
sub params ($self, $params) {
  return $self->_scrub($params,
    sub ($name, $) { $self->is_sensitive_http($name) ? _FILTERED : () });
}

# Returns undef if the body is empty or too big to be sent. A body too big
# as the client sent it is dropped before it is scrubbed and encoded, as
# json_body and sentry-python drop one by its raw size, even if scrubbing
# would have shortened it below the limit.
sub body ($self, $params) {
  return undef unless $params && $params->%*;
  return undef
    if !$self->_fits(_least_json_length($params, $self->_max_body_size));

  my $body = $self->params($params);
  return $self->_fits(length encode_json($body)) ? $body : undef;
}

# A lower bound of the length of the unscrubbed data's JSON, counted only
# until it passes $max (undef: unlimited, nothing counted). Each value
# counts one at least, so that a cycle passes $max too.
sub _least_json_length ($data, $max) {
  return 0 if !defined $max;
  my ($length, @todo) = (0, $data);
  while (@todo && $length <= $max) {
    my $value = pop @todo;
    my $type  = ref $value;
    if ($type eq 'HASH') {
      $length += 1 + length for keys $value->%*;
      push @todo, values $value->%*;
    } elsif ($type eq 'ARRAY') {
      push @todo, $value->@*;
    }
    $length += !$type && defined $value ? 1 + length $value : 1;
  }
  return $length;
}

# A raw JSON request body. Returns undef if it is empty, too big or no valid
# JSON: other SDKs never send raw bodies either, they may hold anything.
sub json_body ($self, $json) {
  return undef unless defined $json && length $json;
  return undef unless $self->_fits(length $json);

  return try_catch(sub { $self->params(decode_json($json)) }, sub ($) {undef});
}

sub _fits ($self, $length) {
  my $max = $self->_max_body_size;
  return !defined $max || $length <= $max;
}

# In bytes, undef if unlimited
sub _max_body_size ($self) {
  my $size = $self->max_request_body_size;
  return undef if $size eq 'always';
  return exists _MAX_BODY_SIZE->{$size} ? _MAX_BODY_SIZE->{$size} : 0;
}

# Keys (of caches, objects in buckets) and file paths often hold ids and
# tokens, e.g. session stores the session id: a credential like the session
# cookie. Unlike sentry-python, the parts that look like one become "*"
# without send_default_pii, as in request names made from URLs.
sub key ($self, $key) {
  return $self->send_default_pii ? $key : parameterize_key($key);
}

# Removes credentials (user:password@) and the fragment and filters sensitive
# query parameters. Servers never receive fragments, but they may hold tokens
# (OAuth implicit flow). Unchanged pairs keep their escaping; the placeholder
# stays unescaped, as Sentry's own scrubber replaces a whole value holding
# an escaped one (e.g. the Referer header).
sub url ($self, $url) {
  my $parsed = Sentry::URL->parse($url);
  return $parsed->clone(
    userinfo => undef,
    query    => $self->_query($parsed),
    fragment => undef
  )->to_string;
}

# Credentials recognized by their form in any text: URLs (for their user
# info, query and fragment), DBI data sources, the values of authorization
# headers and private keys. Each starts at a fixed string or after a word
# boundary, possessively matched: a match is tried at few places, each
# regex takes linear time.
use constant _URL_IN_TEXT =>
  qr{(?<![\w+.-])[[:alpha:]][\w+.-]*+://[^\s"'<>`]++};
use constant _DBI_DSN => qr{(?<![\w:])dbi:\w++:[^\s"'<>`]*+}i;

# A token, not a word of prose ("bearer token"): with a digit or another
# character words have not, an upper case letter after lower case ones
# (eyJ... of JWTs) or long. Only on its line.
use constant _BEARER => qr{
  (?<![\w-])((?i:bearer)[ \t]++)
  (?=[[:alpha:]]*+[\d.~+/_-]|[[:upper:]]?+[[:lower:]]++[[:upper:]]
    |[[:alpha:]]{16})
  [\w.~+/-]++=*+
}x;
use constant _BASIC => qr{(?<![\w-])(basic[ \t]++)([[:alnum:]+/]++=*+)}i;

# Cut ones too: the end may be beyond the length of the value. Up to three
# words before PRIVATE KEY: RSA, EC, OPENSSH, ENCRYPTED, PGP ... BLOCK
use constant _KEY_LABEL => qr{(?:[A-Z0-9]++\ ){0,3}PRIVATE\ KEY(?:\ BLOCK)?};
use constant _PRIVATE_KEY => qr{
  (-----BEGIN\ ${\_KEY_LABEL}-----)
  (.*?)
  (-----END\ ${\_KEY_LABEL}-----|\z)
}xs;

# For any text, e.g. a variable, a log message or a source line: URLs in
# it lose user info and the values of sensitive parameters, so do DBI data
# sources; bearer tokens and basic credentials become "[Filtered]", and so
# does each line of a private key (the lines stay, for source context).
# Numbers are returned untouched, not stringified.
sub text ($self, $text) {
  return $text if !defined $text || ref $text || looks_like_number $text;
  return $self->_text($text);
}

sub _text ($self, $text) {
  # Cheap tests first: most values hold none of these
  my $has_url  = index($text, '://') >= 0 && $text =~ /[@?#]/;
  my $has_key  = index($text, '-----BEGIN') >= 0;
  my $has_word = $text =~ /b(?:earer|asic)/i || $text =~ /dbi:/i;
  return $text if !$has_url && !$has_key && !$has_word;

  $text =~ s{${\_PRIVATE_KEY}}{_with_filtered_lines($1, $2, $3)}ge if $has_key;
  $text =~ s{${\_URL_IN_TEXT}}{$self->_url_in_text(${^MATCH})}gep  if $has_url;
  if ($has_word) {
    $text =~ s{${\_DBI_DSN}}{$self->_data_source(${^MATCH})}gep;
    $text =~ s{${\_BEARER}}{$1${\_FILTERED}}g;
    $text
      =~ s{${\_BASIC}}{_is_basic_credential($2) ? $1 . _FILTERED : ${^MATCH}}gep;
  }
  return $text;
}

sub _with_filtered_lines ($begin, $lines, $end) {
  return $begin . ($lines =~ s/[^\r\n]+/${\_FILTERED}/gr) . $end;
}

# Like url(), but text keeps what it can: a fragment that holds no
# parameters (a route of a single-page application) and the punctuation
# after the URL. Most URLs have nothing to scrub: not parsed.
sub _url_in_text ($self, $url) {
  return $url if $url !~ /[@?#]/;
  ($url, my $punctuation) = _split_punctuation($url);
  my $parsed   = Sentry::URL->parse($url);
  my $fragment = $parsed->fragment;
  $fragment = $self->_query(Sentry::URL->new(query => $fragment))
    if defined $fragment && index($fragment, '=') >= 0;
  return $parsed->clone(
    userinfo => undef,
    query    => $self->_query($parsed),
    fragment => $fragment,
    )->to_string
    . $punctuation;
}

# dbi:Pg:dbname=app;password=...: the attributes are pairs
sub _data_source ($self, $dsn) {
  ($dsn, my $punctuation) = _split_punctuation($dsn);
  return (
    $dsn =~ s{(?<=[:;])([\w.-]++)=([^;]*+)}{
    $self->is_sensitive($1) ? "$1=${\_FILTERED}" : ${^MATCH}
  }gepr
  ) . $punctuation;
}

# The punctuation ending a sentence or parenthesis after a URL, apart. A
# closing bracket the URL opened is its own, e.g. of [Filtered] or
# Wikipedia's A_(b).
use constant _OPENING => { ')' => '(', ']' => '[', '}' => '{' };

sub _split_punctuation ($string) {
  my ($text, $punctuation)
    = $string =~ /\A(.*?)((?<![).,;:!?\]}])[).,;:!?\]}]*+)\z/s;
  while ($punctuation =~ /\A([)\]}])/) {
    my ($close, $open) = ($1, _OPENING->{$1});
    last if _count($text, $open) <= _count($text, $close);
    $text .= $close;
    substr $punctuation, 0, 1, '';
  }
  return ($text, $punctuation);
}

sub _count ($text, $char) {
  return scalar(() = $text =~ /\Q$char\E/g);
}

# A string literal of Perl (also in templates and JSON), up to the end of
# its line if it does not end there: '...', "...", q(...), qq{...} ...
# Its opening, its content and its end (if any) are captured. Without the
# nesting brackets of Perl: no literal holds its own opening delimiter, so
# that literals in literals are as deep as there are kinds.
use constant _LITERAL => do {
  my %closing = ('(' => ')', '{' => '}', '[' => ']', '<' => '>');
  my $quoted  = sub ($prefix, $open) {
    my ($o, $c) = map {quotemeta} $open, $closing{$open} // $open;
    return "($prefix$o)((?:[^$o$c\\\\\\n]++|\\\\.)*+)($c?)";
  };
  my @literals = (
    (map { $quoted->('',        $_) } q{'}, q{"}),
    (map { $quoted->('qq?\s*+', $_) } '(', '{', '[', '<', '/', '|', '!'),
  );
  qr{(?|${\ join '|', @literals})};
};

# A literal assigned to a name: name = '...', name => "...", "name": "...",
# name //= '...'
use constant _ASSIGNED_LITERAL => qr{
  (?<![\w-]) (-{0,2}[[:alpha:]_][\w-]*+)
  (['"]?\}?\s*+(?:=>|(?:\|\||//|\.)?=(?![=~])|:(?!:))\s*+)
  (${\_LITERAL})
}x;

# Hard-coded credentials in source code, as sent in the source lines of
# stack traces: literals assigned to sensitive names, and what text()
# finds. The lines stay as many as they are.
sub source_code ($self, $code) {
  return $code if !defined $code;
  return $self->text($self->_with_masked_literals($code));
}

# Literals of other names are looked into, e.g. JSON in a string. The
# literals inside a literal are of other delimiters: as deep as there are
# kinds of delimiters, each a shorter string.
sub _with_masked_literals ($self, $code) {
  return $code =~ s{${\_ASSIGNED_LITERAL}}{
    my ($name, $separator, $literal, $open, $content, $close)
      = ($1, $2, $3, $4, $5, $6);
    $name . $separator
      . (!$self->is_sensitive($name) ? $self->_with_masked_literals($literal)
      : length $content              ? $open . _FILTERED . $close
      :                                $literal)
  }ger;
}

# Base64 of "user:password", not a word that happens to be Base64
sub _is_basic_credential ($base64) {
  my $decoded = decode_base64($base64);
  return utf8::decode($decoded)
    && $decoded =~ /\A[^\x00-\x1f\x7f]*:[^\x00-\x1f\x7f]*\z/;
}

# The URL without query and fragment, and the filtered query (undef if
# none) apart, as sentry-python records outgoing requests
sub url_and_query ($self, $url) {
  my $parsed = Sentry::URL->parse($url);
  return (
    $parsed->clone(userinfo => undef, query => undef, fragment => undef)
      ->to_string,
    $self->_query($parsed)
  );
}

sub _query ($self, $parsed) {
  my %names = map { ($_ => 1) } $parsed->query_names;
  return $parsed->map_query_pairs($self->_query_pair(_is_oauth_flow(\%names)));
}

sub _query_pair ($self, $oauth_code) {
  return sub ($pair, $name) {
    return $pair if !$self->_is_sensitive_param($name, $oauth_code);
    return ($pair =~ s/=.*//sr) . '=' . _FILTERED;
  };
}

# A parameter may be sensitive by the others: the code of an OAuth flow
sub _is_sensitive_param ($self, $name, $oauth_code) {
  return $self->is_sensitive_http($name) || ($oauth_code && $name eq 'code');
}

# $scrubbed_value for the names (keys of the hash) together, which may be
# those of an OAuth flow
sub _value_of_names ($scrubbed_value, $names) {
  return $scrubbed_value if !_is_oauth_flow($names);
  return sub ($name, $value) {
    $name eq 'code' ? _FILTERED : $scrubbed_value->($name, $value);
  };
}

# Whether the names (keys of the hash) are those of an OAuth flow's
# authorization code
sub _is_oauth_flow ($names) {
  return exists $names->{code} && any { exists $names->{$_} } _OAUTH_FLOW_NAMES;
}

# What the SDK collected for an event: the request, the data and messages
# of breadcrumbs, the message, the parameters of a message template, the
# variables of stack trace frames, and the data of spans (as
# sentry-python's EventScrubber gets them). Not what the application sets
# on the scope: user, extra data, contexts and tags are sent as they are
# set, as the spec demands:
# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-scrubbing
sub event ($self, $event) {

  # The answers of is_sensitive of one event: a scrubber given as option
  # lives as long as the process, and keys may be ids
  $self->{_sensitive} = {};
  $self->{_key_kinds} = {};
  my %scrubbed = $event->%*;
  $scrubbed{breadcrumbs}
    = [map { $self->_with_scrubbed_data($_) } $event->{breadcrumbs}->@*]
    if ref $event->{breadcrumbs} eq 'ARRAY';
  $scrubbed{spans}
    = [map { $self->_with_scrubbed_data($_) } $event->{spans}->@*]
    if ref $event->{spans} eq 'ARRAY';
  $scrubbed{logentry} = $self->_logentry($event->{logentry})
    if ref $event->{logentry} eq 'HASH';
  $scrubbed{message} = $self->text($event->{message})
    if defined $event->{message};
  $scrubbed{request} = $self->_request($event->{request})
    if ref $event->{request} eq 'HASH';

  for my $key (qw(exception threads)) {
    my $values = ref $event->{$key} eq 'HASH' && $event->{$key}{values};
    next if ref $values ne 'ARRAY';
    $scrubbed{$key} = {
      $event->{$key}->%*,
      values =>
        [map { $self->_with_scrubbed_frame_variables($_) } $values->@*],
    };
  }
  return \%scrubbed;
}

# The message of breadcrumbs is often a log message
sub _with_scrubbed_data ($self, $item) {
  return $item if ref $item ne 'HASH';
  my %scrubbed = $item->%*;
  $scrubbed{data} = $self->_scrub_event_data($item->{data})
    if ref $item->{data} eq 'HASH';
  $scrubbed{message} = $self->text($item->{message})
    if defined $item->{message};
  return \%scrubbed;
}

# With parameters, the message is their template: a parameterized form,
# which must not be scrubbed (only the parameters and the text formatted
# with them are).
# https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization
sub _logentry ($self, $logentry) {
  my %scrubbed      = $logentry->%*;
  my $params        = $logentry->{params};
  my $parameterized = ref $params eq 'ARRAY' ? $params->@* : ref $params;
  defined $logentry->{$_} and $scrubbed{$_} = $self->text($logentry->{$_})
    for $parameterized ? 'formatted' : qw(message formatted);
  $scrubbed{params}
    = ref $params eq 'ARRAY'
    ? [map { ref $_ ? $self->_scrub_event_data($_) : $self->text($_) } @$params]
    : $self->_scrub_event_data($params)
    if ref $params;
  return \%scrubbed;
}

sub _with_scrubbed_frame_variables ($self, $value) {
  my $stacktrace = ref $value eq 'HASH'      && $value->{stacktrace};
  my $frames     = ref $stacktrace eq 'HASH' && $stacktrace->{frames};
  return $value if ref $frames ne 'ARRAY';
  return {
    $value->%*,
    stacktrace => {
      $stacktrace->%*,
      frames => [
        map {
          ref $_ eq 'HASH' && ref $_->{vars} eq 'HASH'
            ? { $_->%*, vars => $self->_scrub_event_data($_->{vars}) }
            : $_
        } $frames->@*
      ],
    },
  };
}

sub _request ($self, $request) {
  my %scrubbed = $request->%*;
  $scrubbed{url} = $self->url($request->{url}) if defined $request->{url};
  my $headers = $request->{headers};
  $scrubbed{headers}
    = ref $headers eq 'HASH'
    ? $self->headers($headers)
    : ref $headers eq 'ARRAY' ? $self->_pairs(
      $headers,
      sub ($name, $value) { $self->_header_value(_header_name($name), $value) }
    )
    : $headers;
  $scrubbed{env} = $self->env($request->{env}) if ref $request->{env} eq 'HASH';
  $scrubbed{data} = $self->_scrub_request_data($request->{data})
    if ref $request->{data};

  my $query = $request->{query_string};
  $scrubbed{query_string}
    = ref $query eq 'ARRAY' ? $self->_query_pairs($query)
    : ref $query            ? $self->_scrub_request_data($query)
    : defined $query        ? $self->_query(Sentry::URL->new(query => $query))
    :                         undef;

  my $cookies = $request->{cookies};
  $scrubbed{cookies}
    = !defined $cookies || !$self->send_default_pii ? undef
    : ref $cookies ? $self->_scrub($cookies, $self->_cookie_value)
    :                $self->_cookie_header($cookies);

  return { map { ($_ => $scrubbed{$_}) }
    grep { defined $scrubbed{$_} } keys %scrubbed };
}

sub _query_pairs ($self, $pairs) {
  my %names      = map { ref $_ eq 'ARRAY' ? ($_->[0] => 1) : () } $pairs->@*;
  my $oauth_code = _is_oauth_flow(\%names);
  return $self->_pairs(
    $pairs,
    sub ($name, $value) {
      $self->_is_sensitive_param($name, $oauth_code) ? _FILTERED : $value;
    }
  );
}

# Pairs as array refs, as Sentry's protocol allows for headers and query
sub _pairs ($self, $pairs, $value_of) {
  return [
    map {
      ref $_ eq 'ARRAY' && $_->@* == 2
        ? [$_->[0], $value_of->($_->[0], $_->[1])]
        : $_
    } $pairs->@*
  ];
}

sub _scrub_event_data ($self, $data) {
  return $self->_scrub($data,
    sub ($name, $value) { $self->_event_value($name, $value) });
}

# Like event data, with the names of HTTP data
sub _scrub_request_data ($self, $data) {
  return $self->_scrub(
    $data,
    sub ($name, $value) {
      $self->is_sensitive_http($name)
        ? _FILTERED
        : $self->_event_value($name, $value);
    }
  );
}

# $scrubbed_value returns the value of a key, or nothing to scrub inside it.
# The data of events is normalized before, that of other callers may hold
# cycles: they are broken as by Sentry::Normalizer.
sub _scrub ($self, $data,
  $scrubbed_value
    = sub ($name, $) { $self->is_sensitive($name) ? _FILTERED : () }) {
  return $self->_scrubbed($data, $scrubbed_value, {});
}

sub _scrubbed ($self, $data, $scrubbed_value, $ancestors) {
  my $type = ref $data;
  if (!$type) {
    return
      defined $data && !looks_like_number $data ? $self->_text($data) : $data;
  }
  return $data if $type ne 'HASH' && $type ne 'ARRAY';

  my $address = refaddr $data;
  return '[Circular ~]' if $ancestors->{$address};
  local $ancestors->{$address} = 1;    ## no critic (Variables::ProhibitLocalVars)

  return $self->_scrubbed_list($data, $scrubbed_value, $ancestors)
    if $type eq 'ARRAY';

  my $value_of = _value_of_names($scrubbed_value, $data);
  my %scrubbed;
  for my $name (keys $data->%*) {
    my @value = $value_of->($name, $data->{$name});
    $scrubbed{$name}
      = @value
      ? $value[0]
      : $self->_scrubbed($data->{$name}, $scrubbed_value, $ancestors);
  }
  return \%scrubbed;
}

# Named arguments are lists of names and values: (user => 'jane',
# password => '...'). A list is taken for one only if its elements at even
# positions all look like names, so that other lists of words or data are
# not mistaken for one. A trailing marker of a cut list (see
# Sentry::Normalizer) does not count.
use constant _NAME => qr/\A-{0,2}[[:alpha:]_][\w.-]{0,63}\z/;

sub _scrubbed_list ($self, $list, $scrubbed_value, $ancestors) {
  my $last = $list->[-1];
  my $length
    = $list->@* - (defined $last && !ref $last && $last eq _CUT ? 1 : 0);
  my @names = $length % 2 ? () : $list->@[map { 2 * $_ } 0 .. $length / 2 - 1];
  my %name_at;
  %name_at = map { (2 * $_ + 1 => $names[$_]) } 0 .. $#names
    if @names && all { defined && !ref && $_ =~ _NAME } @names;
  my $value_of = _value_of_names($scrubbed_value, { reverse %name_at });

  my @scrubbed;
  for my $index (0 .. $list->$#*) {
    my $value = $list->[$index];
    my @value
      = exists $name_at{$index} ? $value_of->($name_at{$index}, $value) : ();
    push @scrubbed,
      @value
      ? $value[0]
      : $self->_scrubbed($value, $scrubbed_value, $ancestors);
  }
  return \@scrubbed;
}

1;

=encoding utf8

=head1 NAME

Sentry::DataScrubber - Removes credentials and personal data from request data

=head1 SYNOPSIS

  my $scrubber = Sentry::DataScrubber->from_current_client;

  my $request = {
    url          => $scrubber->url($url),
    query_string => $scrubber->params(\%query),
    data         => $scrubber->body(\%form),
    headers      => $scrubber->headers(\%headers),
    cookies      => $scrubber->cookies(\%cookies),
    env          => $scrubber->env(\%ENV),
  };

=head1 DESCRIPTION

Used by the framework plugins and HTTP client integrations before request
data leaves the process, and by the client on every event (see L</"event">).

Values of sensitive names (keys, parameters, headers, cookies) are replaced
by C<[Filtered]>, regardless of C<send_default_pii>. Names are compared in
lower case, split into words at C<->, C<_>, C<.>, spaces and camel case
(C<xApiKey> becomes C<x api key>), so that unrelated names like C<author> or
C<session_count> are kept. A name is sensitive if

=over 4

=item * without separators, it contains C<password>, C<passwd>,
C<passphrase>, C<passcode>, C<passwort>, C<kennwort>, C<bindpw>, C<dbpass>,
C<dbpw>, C<secret>, C<token>, C<credential>, C<bearer>, C<csrf>, C<xsrf>,
C<sessid>, C<sessionid>, C<sessionkey>, C<oauthverifier>, C<codeverifier>,
C<clientassertion>, C<samlrequest>, C<samlresponse>, C<samlart>,
C<wpnonce>, C<cardnumber>, C<ccnumber>, C<privkey>, names of session and
login cookies (C<shibsession>, C<oauth2proxy>, C<rememberme>,
C<aspnetcoreidentity>, C<aspnetcorecookies>, C<aspxauth>, C<castgc>),
C<key> preceded by
C<access>, C<api>, C<auth>, C<client>, C<encryption>, C<license>,
C<private>, C<signing>, C<ssh> or C<subscription>, or C<url> or C<uri>
preceded by C<database>, C<db>, C<redis>, C<mongo>, C<mongodb>, C<amqp>,
C<rabbitmq>, C<postgres>, C<postgresql>, C<pg>, C<mysql>, C<mariadb>,
C<broker> or C<webhook> (connection strings hold passwords); also inside a
word (C<accesstoken>, C<PassWord>, C<AWSAccessKeyId>, C<PHPSESSID>,
C<LDAP_BINDPW>; but also C<secretary> or C<token_count>),

=item * one of its words is C<pass>, C<pw>, C<pwd>, C<pin>, C<otp>,
C<totp>, C<hotp>, C<dsn>, C<auth>, C<authorization>, C<authentication>,
C<jwt>, C<hmac> (C<X-Shopify-Hmac-Sha256>), C<cvv>, C<cvv2>, C<cvc>,
C<cvc2>, C<iban> or C<ssn>, or its words are C<conn str>,
C<connection string> or similar,

=item * its last word is C<session>, C<sid>, C<signature>, C<sig>,
C<nonce>, C<pem>, C<ticket> or C<tkt>, possibly followed by a number
(e.g. C<laravel_session>, C<connect.sid>, C<X-Amz-Signature>,
C<X-Hub-Signature-256>, C<_wpnonce>, C<ssl_pem>, C<auth_tkt>; on purpose
also the C<support_ticket> of a help desk: CAS and Kerberos tickets are
credentials),

=item * it is just C<key> (API keys in URLs) or C<symfony> (a session
cookie), or it starts with C<wordpress_logged_in> or C<wordpress_sec>
(WordPress' login cookies),

=item * it is C<code> next to C<state>, C<session_state>,
C<redirect_uri>, C<grant_type>, C<code_verifier> or C<client_id> in the
same hash, query or list of pairs: the authorization code of an OAuth
flow. Elsewhere C<code> is too common a name (error and status codes),

=item * or it is on the L</"denylist">.

=back

Names of HTTP data (headers, cookies, query and form or JSON parameters,
also those of URLs in text) are sensitive as well if they contain one of
the terms of the spec's
L<sensitive denylist|https://develop.sentry.dev/sdk/foundations/client/data-collection/#sensitive-denylist>
anywhere, in any case: C<auth>, C<token>, C<secret>, C<password>,
C<passwd>, C<pwd>, C<key>, C<jwt>, C<bearer>, C<sso>, C<saml>, C<csrf>,
C<xsrf>, C<credentials>, C<session>, C<sid> and C<identity>. So the spec
demands; it filters C<author>, C<keyword> or C<sort_key>, too. Other data
(variables, the data of breadcrumbs and spans, source code) is matched by
the rules above only: words like C<keys> or C<inside> are common there.

Lists are scrubbed as named arguments, C<< (user => 'jane', password =>
'...') >>, if they have an even number of elements and every element at an
even position (0, 2, ...) looks like a name: a string of up to 64 letters,
digits, C<_>, C<.> and C<->, not starting with a digit, possibly after one
or two C<-> (C<< -password => ... >>). The element after a sensitive name
is filtered then. A trailing C<[MaxProperties ~]> of a cut list does not
count. A list of words of even length may lose the word following a
sensitive one; lists with a number, a reference, C<undef> or a longer text
at an even position are never taken for named arguments.

This covers the C<DEFAULT_DENYLIST> of Sentry's Python SDK (2.x,
C<sentry_sdk/scrubber.py>) and Relay's default PII rules, with word
boundaries for the ambiguous names, and further names of credentials and
payment data that SDK leaves to the server.

A cookie without name, a token without C<=> (C<Cookie: a=1; token>), is
a value (RFC 6265bis) and always filtered: as C<[Filtered]> in a C<Cookie>
header given as string, under the empty name in parsed cookies.

Without C<send_default_pii> the C<Cookie> and C<Set-Cookie> headers, cookies,
client IP headers (C<X-Forwarded-For>, C<X-Real-IP>, C<Forwarded>,
C<Forwarded-For>, C<X-Forwarded>, C<X-Original-Forwarded-For>,
C<True-Client-IP>, C<CF-Connecting-IP>, C<CF-Connecting-IPv6>, C<Client-IP>,
C<X-Client-IP>, C<X-Cluster-Client-IP>, C<Fastly-Client-IP>,
C<Fly-Client-IP>, C<X-Azure-ClientIP>, C<X-Appengine-User-IP>,
C<X-Envoy-External-Address>, C<X-ProxyUser-Ip>), the headers with which
authenticating proxies pass on the user (C<Remote-User>, C<X-Remote-User>,
C<X-Forwarded-User>, C<X-Forwarded-Email>,
C<X-Forwarded-Preferred-Username>, C<X-Amzn-Oidc-Identity>,
C<X-Amzn-Oidc-Data>, C<X-MS-Client-Principal>,
C<X-MS-Client-Principal-Name>, C<X-MS-Client-Principal-Id>,
C<X-Goog-Authenticated-User-Email>, C<X-Goog-Authenticated-User-Id>,
C<X-Userinfo>, C<X-Forwarded-Groups>,
C<Cf-Access-Authenticated-User-Email>, and client certificates:
C<X-SSL-Client-Cert>, C<X-SSL-Client-S-DN>, C<X-SSL-Client-DN>,
C<X-Client-Cert>, C<X-Forwarded-Client-Cert>, C<X-ARR-ClientCert>,
C<X-Amzn-Mtls-Clientcert> and its C<-Leaf>, C<-Subject>, C<-Issuer> and
C<-Serial-Number> variants) and C<REMOTE_ADDR> are
left out or filtered as well. With it, the cookies are sent, those with
sensitive names filtered. The C<Cookie> and C<Set-Cookie> headers, which
hold all cookies at once, are always filtered, as in Sentry's Python SDK;
so are keys named like them in event data (e.g. C<HTTP_COOKIE>).

Headers holding URLs (C<Referer>, C<Origin>, C<X-Original-URL>,
C<X-Rewrite-URL>, C<X-Original-URI>, C<X-Forwarded-Uri>, C<X-Forwarded-Url>)
are scrubbed like the request URL, see L</"url">.

The strings of parameters, of event data and of other headers are
scrubbed by their form as well, see L</"text">.

=head1 ATTRIBUTES

=head2 denylist

  my $scrubber = Sentry::DataScrubber->new(
    denylist => ['customer_id', qr/\Ainternal-/i]);

Further sensitive names. A string matches names that are equal to it apart
from case and separators (C<customer_id> matches C<CustomerId> and
C<CUSTOMER-ID>, but not C<X-Customer-Id>); a regex is matched against the
name as it is. See L<Sentry::SDK/"denylist">.

=head2 pii_denylist

  my $scrubber = Sentry::DataScrubber->new(pii_denylist => ['birth_date']);

Names of personal data, matched like those of L</denylist>, filtered only
without L</send_default_pii>. See L<Sentry::SDK/"pii_denylist">.

=head2 send_default_pii

=head2 max_request_body_size

See L<Sentry::SDK/"send_default_pii"> and
L<Sentry::SDK/"max_request_body_size">.

=head1 METHODS

=head2 from_current_client

  my $scrubber = Sentry::DataScrubber->from_current_client;
  my $scrubber = Sentry::DataScrubber->from_current_client(@names);

A scrubber configured with the options of the current client. Further
sensitive names, e.g. the session cookie of a framework, are added to its
L</"denylist">.

=head2 from_options

  my $scrubber = Sentry::DataScrubber->from_options($client->get_options);

Like L</"from_current_client">, with the options given.

=head2 in_effect

  my $scrubber = Sentry::DataScrubber->in_effect($options, @names);

What scrubs events under the options: the option C<event_scrubber>, which
may be false to scrub nothing, or else L</"from_options"> with the further
sensitive names, e.g. the session cookie of the request.

=head2 event

  my $scrubbed = $scrubber->event($event);

A copy of the event with what the SDK collects scrubbed, like the
C<EventScrubber> of Sentry's Python SDK: the request (as described above;
a C<query_string> may be a string), the C<data> of breadcrumbs and of
C<spans>, recursively, the parameters of a message template and the
variables of stack trace frames. Keys named like headers are scrubbed like
them there, e.g. C<HTTP_COOKIE> in a copy of the environment; without
C<send_default_pii>, keys of personal data (C<ip_address>, C<remote_addr>)
are filtered as well. Headers and query strings may also be lists of
pairs. The message (C<logentry> and C<message>) and the messages of
breadcrumbs are scrubbed by their form, see L</"text">; a C<logentry>
with parameters is the parameters' template, which is not scrubbed, only
the parameters and the C<formatted> text are
(L<parameterization|https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization>).

What the application sets on the scope, the C<user>, C<extra> data,
C<contexts> and C<tags>, is sent as it was set, as the spec
demands (L<user-set data|https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-scrubbing>).

=head2 is_sensitive

  $scrubber->is_sensitive('X-Api-Key'); # true

Whether the value of a name must be filtered, see L</"DESCRIPTION">.

=head2 is_sensitive_http

  $scrubber->is_sensitive_http('X-Auth-Mode'); # true

Like L</"is_sensitive">, for the name of a header, cookie or parameter:
also true if it contains a term of the spec's sensitive denylist (see
L</"DESCRIPTION">).

=head2 headers

  my $headers = $scrubber->headers({ Authorization => '...' });

Accepts names in HTTP (C<Content-Type>) and CGI (C<HTTP_CONTENT_TYPE>) form.

=head2 cookies

  my $cookies = $scrubber->cookies({ lang => 'de', '' => 'token' });

Filters the values of sensitive cookies, and the cookies without name,
which come under the empty name (see
L<Sentry::Web::RequestData/"parse_cookies">). Returns undef without
C<send_default_pii>.

=head2 env

Returns the allowed environment variables only.

=head2 data

  my $scrubbed = $scrubber->data({ user => 'jane', password => 'S3cret' });

Filters the values of sensitive names in any data, recursively, e.g. a
reference thrown as exception. The terms of the spec's denylist (see
L</"is_sensitive_http">) are for HTTP data only.

=head2 params

Filters query or form parameters, recursively for nested structures, with
the names of HTTP data (see L</"is_sensitive_http">).

=head2 body

  my $data = $scrubber->body(\%form_params);

Like L</"params">, but returns undef if the parameters are empty or exceed
C<max_request_body_size>, as JSON. Parameters too big before scrubbing are
left out without scrubbing them, as a raw body would be, even if
scrubbing would have shortened them enough.

=head2 json_body

  my $data = $scrubber->json_body($raw_json);

Decodes and filters a JSON request body. Returns undef if the body is empty,
exceeds C<max_request_body_size> or is no valid JSON.

=head2 key

  my $shown = $scrubber->key('session:3f9a1c2e7b5d4a6f');    # "session:*"

A cache key, object key or file path as recorded: without
L</send_default_pii>, its C<:>- or C</>-separated parts that look like ids
or tokens replaced by C<*>.

=head2 text

  $scrubber->text('GET https://jane:pw@example.com/?token=abc');
  # "GET https://example.com/?token=[Filtered]"

Removes credentials recognized by their form from any text, whatever
name it has:

=over 4

=item * URLs (C<scheme://...> up to the next space or quote, without
punctuation at its end) lose their user info, and the values of sensitive
query parameters become C<[Filtered]>, as with L</"url">. Unlike there,
the fragment is kept, with its sensitive parameters filtered if it holds
parameters (C<#access_token=...>), so that routes like C<#/users/42>
stay.

=item * The values of sensitive attributes of DBI data sources
(C<dbi:Pg:dbname=app;password=...>) become C<[Filtered]>.

=item * C<Bearer> tokens (C<Bearer eyJ...>, any case) become
C<Bearer [Filtered]>, if they look like one: with a digit or one of
C<. ~ + / _ ->, an upper case letter after lower case ones, or 16 letters
or more; C<bearer token> in prose is kept.

=item * C<Basic> credentials become C<Basic [Filtered]> if they are Base64
of C<user:password>; C<Basic settings> is kept.

=item * Every line of a private key in PEM form (C<-----BEGIN ... PRIVATE
KEY----->, also cut off before its end) becomes C<[Filtered]>; the lines
stay, so that source lines keep their numbers.

=back

Numbers, references and C<undef> are returned as they are. Every rule
takes time linear in the length of the text.

=head2 source_code

  $scrubber->source_code(qq{my \$password = 'S3cret';\n});
  # "my $password = '[Filtered]';\n"

Masks hard-coded credentials in source code, for the source lines of stack
traces: string literals assigned to sensitive names (with C<=>, C<< => >>
or C<:>, the name possibly quoted or a hash key, e.g. C<$password = '...'>,
C<< api_key => "..." >>, C<$h{'token'} = q(...)>, C<"secret": "...">) keep
their quotes around C<[Filtered]>; then L</"text"> applies. Literals
assigned to other names are looked into, e.g. JSON in a string. A literal
not ended on its line is masked up to the end of the line; brackets
nested inside C<q()> end it early. Not masked are positional literals
(C<< DBI->connect($dsn, 'user', 'S3cret') >>, C<< $ua->password('...') >>,
C<my ($user, $password) = (...)>), numbers, heredocs and values not
written as literals: see L<Sentry::SDK/"source_context_exclude">. The
built-in names and L</denylist> apply; L<Sentry::SDK/"event_scrubber">
does not. The lines stay as many as they are.
Takes time linear in the length of the code.

=head2 url

Removes user info and the fragment and replaces the values of sensitive
query parameters by C<[Filtered]>, unescaped.

=head2 url_and_query

  my ($url, $query) = $scrubber->url_and_query($url);

The URL without user info, query and fragment, and the query with the
values of sensitive parameters replaced by C<[Filtered]> (undef if the URL
has none). For data of outgoing requests (C<url> and C<http.query>).

=cut
