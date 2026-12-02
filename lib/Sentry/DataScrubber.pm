package Sentry::DataScrubber;
use Mojo::Base -base, -signatures;

use List::Util qw(pairmap);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::URL;
use Readonly qw(Readonly);
use Sentry::Hub;
use Try::Tiny qw(catch try);

Readonly my $FILTERED => '[Filtered]';

# Matched against the words of a name, joined and enclosed by "_" (see
# _words), so that e.g. "author" or "session_count" are not mistaken for
# credentials. Credentials are always filtered, whatever send_default_pii says.
Readonly my $SENSITIVE_WORDS => qr/
  # Filtered inside words too ("accesstoken", "password2"): leaking a
  # credential is worse than filtering "secretary"
    password|passwd|passphrase|secret|token|credential|bearer
  | apikey|privatekey|csrf|xsrf|sessid|sessionid
  | _(?:pwd|auth|authorization|authentication|jwt)_
  | _(?:api|private)_key_
  | _session_(?:id|key)_
  # Too generic in other positions: "session_count", "signature_version"
  | _(?:session|sid|signature|sig)_\z
  # Only on its own, e.g. API keys in URLs; "sort_key" is no credential
  | \A_key_\z
/x;

# Personal data (who is the user), only sent with send_default_pii
Readonly my %CLIENT_IP_HEADERS => map { $_ => 1 } qw(
  cf-connecting-ip fastly-client-ip forwarded forwarded-for true-client-ip
  x-client-ip x-cluster-client-ip x-forwarded x-forwarded-for x-real-ip
);
Readonly my %COOKIE_HEADERS => map { $_ => 1 } qw(cookie set-cookie);

# Sentry's convention for request.env; REMOTE_ADDR identifies the user
Readonly my @ENV_ALLOWLIST     => qw(SERVER_NAME SERVER_PORT);
Readonly my @PII_ENV_ALLOWLIST => qw(REMOTE_ADDR);

Readonly my %MAX_BODY_SIZE => (never => 0, small => 1_000, medium => 10_000);

has send_default_pii      => 0;
has max_request_body_size => 'medium';

sub from_current_client ($package) {
  my $client  = Sentry::Hub->get_current_hub->client;
  my $options = $client ? $client->get_options : {};

  return $package->new(
    send_default_pii      => $options->{send_default_pii}      // 0,
    max_request_body_size => $options->{max_request_body_size} // 'medium',
  );
}

sub is_sensitive ($self, $name) {
  return _words($name) =~ $SENSITIVE_WORDS;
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
    map { (
      $_ => $self->_header_value(lc s/^HTTP_//r =~ tr/_/-/r, $headers->{$_})
    ) } keys $headers->%*
  };
}

sub _header_value ($self, $name, $value) {
  return $FILTERED if $self->is_sensitive($name);

  if ($COOKIE_HEADERS{$name}) {
    return $self->send_default_pii ? $self->_cookie_header($value) : $FILTERED;
  }

  return $FILTERED if $CLIENT_IP_HEADERS{$name} && !$self->send_default_pii;
  return $value;
}

# Filters the values of sensitive cookies, like cookies() does. Commas
# separate cookies too: Mojo::Headers->to_hash joins repeated headers with
# them.
sub _cookie_header ($self, $value) {
  return $value unless defined $value;
  return $value =~ s{((?:\A|[;,])\s*([^=;,]+?)\s*=\s*)([^;,]*)}{
    my ($prefix, $name, $cookie) = ($1, $2, $3);
    $prefix . ($self->is_sensitive($name) ? $FILTERED : $cookie)
  }ger;
}

sub cookies ($self, $cookies) {
  return undef unless $self->send_default_pii;
  return $self->params($cookies);
}

sub env ($self, $env) {
  my @names
    = (@ENV_ALLOWLIST, $self->send_default_pii ? @PII_ENV_ALLOWLIST : ());
  return { map { ($_ => $env->{$_}) } grep { defined $env->{$_} } @names };
}

# Query string or form parameters, possibly nested (JSON)
sub params ($self, $params) {
  return $self->_scrub($params);
}

# Returns undef if the body is empty or too big to be sent
sub body ($self, $params) {
  return undef unless $params && $params->%*;

  my $body = $self->params($params);
  return $self->_fits(length encode_json($body)) ? $body : undef;
}

# A raw JSON request body. Returns undef if it is empty, too big or no valid
# JSON: other SDKs never send raw bodies either, they may hold anything.
sub json_body ($self, $json) {
  return undef unless defined $json && length $json;
  return undef unless $self->_fits(length $json);

  return try { $self->params(decode_json($json)) } catch {undef};
}

sub _fits ($self, $length) {
  my $size = $self->max_request_body_size;
  return $size eq 'always' || $length <= ($MAX_BODY_SIZE{$size} // 0);
}

# Removes credentials (user:password@) and the fragment and filters sensitive
# query parameters. Servers never receive fragments, but they may hold tokens
# (OAuth implicit flow).
sub url ($self, $url) {
  my $parsed = Mojo::URL->new("$url");
  $parsed->userinfo(undef)->fragment(undef);

  my $query = $parsed->query;
  $query->pairs([
    pairmap { ($a => $self->is_sensitive($a) ? $FILTERED : $b) }
    $query->pairs->@*
  ]);

  return $parsed->to_string;
}

sub _scrub ($self, $data) {
  if (ref $data eq 'HASH') {
    return {
      map { ($_ => $self->is_sensitive($_)
        ? $FILTERED
        : $self->_scrub($data->{$_})) } keys $data->%*
    };
  }

  return [map { $self->_scrub($_) } $data->@*] if ref $data eq 'ARRAY';
  return $data;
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
data leaves the process.

Values of sensitive names (keys, parameters, headers, cookies) are replaced
by C<[Filtered]>, regardless of C<send_default_pii>. Names are split into words
at C<->, C<_>, C<.>, spaces and camel case (C<xApiKey> becomes C<x api key>),
so that unrelated names like C<author> or C<session_count> are kept. A name is
sensitive if

=over 4

=item * it contains C<password>, C<passwd>, C<passphrase>, C<secret>,
C<token>, C<credential>, C<bearer>, C<apikey>, C<privatekey>, C<csrf>,
C<xsrf>, C<sessid> or C<sessionid>, also inside a word (C<accesstoken>,
C<password2>, C<PHPSESSID>; but also C<secretary> or C<token_count>),

=item * one of its words is C<pwd>, C<auth>, C<authorization>,
C<authentication> or C<jwt>,

=item * it contains the words C<api key>, C<private key>, C<session id> or
C<session key>,

=item * its last word is C<session>, C<sid>, C<signature> or C<sig> (e.g.
C<laravel_session>, C<connect.sid>, C<X-Amz-Signature>),

=item * or it is just C<key> (API keys in URLs).

=back

This follows the default deny list of Sentry's Python SDK and Relay's default
PII rules, with word boundaries for the ambiguous names.

Without C<send_default_pii> the C<Cookie> and C<Set-Cookie> headers, cookies,
client IP headers (C<X-Forwarded-For>, C<X-Real-IP>, C<Forwarded>,
C<Forwarded-For>, C<X-Forwarded>, C<True-Client-IP>, C<CF-Connecting-IP>,
C<X-Client-IP>, C<X-Cluster-Client-IP>, C<Fastly-Client-IP>) and
C<REMOTE_ADDR> are left out or filtered as well. With it, sensitive cookies
are still filtered, also inside the C<Cookie> header.

=head1 ATTRIBUTES

=head2 send_default_pii

=head2 max_request_body_size

See L<Sentry::SDK/"send_default_pii"> and
L<Sentry::SDK/"max_request_body_size">.

=head1 METHODS

=head2 from_current_client

  my $scrubber = Sentry::DataScrubber->from_current_client;

A scrubber configured with the options of the current client.

=head2 is_sensitive

  $scrubber->is_sensitive('X-Api-Key'); # true

Whether the value of a name must be filtered, see L</"DESCRIPTION">.

=head2 headers

  my $headers = $scrubber->headers({ Authorization => '...' });

Accepts names in HTTP (C<Content-Type>) and CGI (C<HTTP_CONTENT_TYPE>) form.

=head2 cookies

Returns undef without C<send_default_pii>.

=head2 env

Returns the allowed environment variables only.

=head2 params

Filters query or form parameters, recursively for nested structures.

=head2 body

  my $data = $scrubber->body(\%form_params);

Like L</"params">, but returns undef if the parameters are empty or exceed
C<max_request_body_size>.

=head2 json_body

  my $data = $scrubber->json_body($raw_json);

Decodes and filters a JSON request body. Returns undef if the body is empty,
exceeds C<max_request_body_size> or is no valid JSON.

=head2 url

Removes user info and the fragment and filters sensitive query parameters.

=cut
