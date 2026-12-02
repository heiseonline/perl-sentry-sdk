package Sentry::DataScrubber;
use Mojo::Base -base, -signatures;

use List::Util qw(any);
use Mojo::JSON qw(encode_json);
use Mojo::URL;
use Readonly;
use Sentry::Hub;

Readonly my $FILTERED => '[Filtered]';

# Credentials are always filtered, whatever send_default_pii says
Readonly my $SENSITIVE_KEY =>
  qr/passw(?:or)?d|secret|token|api[-_]?key|session|csrf|xsrf|auth|credential|private[-_]?key/i;

# Personal data (who is the user), only sent with send_default_pii
Readonly my %PII_HEADERS => map { $_ => 1 }
  qw(cookie set-cookie x-forwarded-for x-real-ip forwarded);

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

# Accepts header names in HTTP (Content-Type) and CGI (HTTP_CONTENT_TYPE) form
sub headers ($self, $headers) {
  return {
    map {
      my $name = lc s/^HTTP_//r =~ tr/_/-/r;
      my $hide = $name          =~ $SENSITIVE_KEY
        || ($PII_HEADERS{$name} && !$self->send_default_pii);
      ($_ => $hide ? $FILTERED : $headers->{$_})
    } keys $headers->%*
  };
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
  return _scrub($params);
}

# Returns undef if the body is empty or too big to be sent
sub body ($self, $params) {
  return undef unless $params && $params->%*;

  my $body = $self->params($params);
  my $size = $self->max_request_body_size;
  return $body if $size eq 'always';
  return
    length(encode_json($body)) > ($MAX_BODY_SIZE{$size} // 0) ? undef : $body;
}

# Removes credentials (user:password@) and filters sensitive query parameters
sub url ($self, $url) {
  my $parsed = Mojo::URL->new("$url");
  $parsed->userinfo(undef);

  my $pairs = $parsed->query->pairs;
  for (my $i = 0; $i < $pairs->@*; $i += 2) {
    $pairs->[$i + 1] = $FILTERED if $pairs->[$i] =~ $SENSITIVE_KEY;
  }

  return $parsed->to_string;
}

sub _scrub ($data) {
  if (ref $data eq 'HASH') {
    return {
      map { ($_ => $_ =~ $SENSITIVE_KEY ? $FILTERED : _scrub($data->{$_})) }
        keys $data->%* };
  }

  return [map { _scrub($_) } $data->@*] if ref $data eq 'ARRAY';
  return $data;
}

1;
