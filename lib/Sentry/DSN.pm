package Sentry::DSN;
use Sentry::Internal::Base -base;

use Socket                qw(AF_INET AF_INET6 inet_ntop inet_pton);
use Sentry::Result        ();
use Sentry::Internal::URL ();

# Why a string is no DSN: https://<key>@<host>/<project id>
use constant {
  NOT_HTTP      => 'not http or https',
  NO_HOST       => 'no host',
  NO_PUBLIC_KEY => 'no public key',
  NO_PROJECT_ID => 'no project id',
};

# Loopback and private networks: a DSN pointing there is a local or
# in-house relay. Only IP literals count, a host name may resolve anywhere.
use constant _LOOPBACK_NETWORKS =>
  ([AF_INET, '127.0.0.0', 8], [AF_INET6, '::1', 128]);
use constant _PRIVATE_NETWORKS => (
  _LOOPBACK_NETWORKS,
  [AF_INET,  '10.0.0.0',    8],
  [AF_INET,  '172.16.0.0',  12],
  [AF_INET,  '192.168.0.0', 16],
  [AF_INET,  '169.254.0.0', 16],
  [AF_INET6, 'fc00::',      7],
  [AF_INET6, 'fe80::',      10],
);

use constant
  _IPV4_MAPPED_PREFIX => substr inet_pton(AF_INET6, '::ffff:0.0.0.0'),
  0, 12;

has '_url';
has protocol =>
  (is => 'lazy', default => sub ($self) { $self->_url->protocol });
has user => (
  is      => 'lazy',
  default => sub ($self) { $self->_parse_user($self->_url->userinfo // '') }
);
has pass => (
  is      => 'lazy',
  default => sub ($self) { $self->_parse_pass($self->_url->userinfo // '') }
);
has host => (is => 'lazy', default => sub ($self) { $self->_url->host });
has port => (is => 'lazy', default => sub ($self) { $self->_url->port });
has path => (is => 'lazy', default => sub ($self) { $self->_path_parts->[0] });
has project_id =>
  (is => 'lazy', default => sub ($self) { $self->_path_parts->[1] });
has host_port =>
  (is => 'lazy', default => sub ($self) { $self->_url->host_port });

# Sentry's SaaS hosts name the organization: o123.ingest.sentry.io
has org_id => (
  is      => 'lazy',
  default => sub ($self) { ($self->host // '') =~ /\Ao(\d+)\./ ? $1 : undef }
);

sub parse ($package, $string) {
  my $dsn = $package->new(_url => Sentry::Internal::URL->parse($string // ''));
  my $reason
    = ($dsn->protocol // '') !~ /\Ahttps?\z/ ? NOT_HTTP
    : !length($dsn->host // '')              ? NO_HOST
    : !length($dsn->user // '')              ? NO_PUBLIC_KEY
    : !defined $dsn->project_id              ? NO_PROJECT_ID
    :                                          undef;
  return
    defined $reason ? Sentry::Result->fail($reason) : Sentry::Result->ok($dsn);
}

# With the secret key, if any: for the SDK's own processes
sub to_string ($self) {
  return $self->_url->to_string;
}

# The secret key is deprecated and must not be sent along with events
sub to_public_string ($self) {
  my $userinfo = $self->_url->userinfo;
  return $self->_url->clone(
    userinfo => defined $userinfo ? $userinfo =~ s/:.*//sr : undef)
    ->to_string;
}

# Below /api/<project id>/: envelope, store, security, minidump ...
sub is_endpoint ($self, $url) {
  my $parsed = Sentry::Internal::URL->parse($url);
  return !!0 if lc($parsed->host // '') ne lc $self->host;
  return !!0 if _port($parsed) ne _port($self->_url);
  my $prefix = $self->path . '/api/' . $self->project_id . '/';
  return index($parsed->path // '', $prefix) == 0;
}

sub _port ($url) {
  return $url->port // $url->default_port // '';
}

sub is_on_private_network ($self) {
  return $self->_is_in([_PRIVATE_NETWORKS]);
}

# The process's own host: where tests run their Sentry
sub is_on_loopback ($self) {
  return $self->_is_in([_LOOPBACK_NETWORKS]);
}

sub _is_in ($self, $networks) {
  my $host = $self->host;
  return lc $host eq 'localhost'
    || _is_address_in($host =~ s/\A\[(.*)\]\z/$1/r, $networks);
}

# The zone of a link-local IPv6 address (fe80::1%eth0, in URLs %25eth0)
# does not change the network, nor does writing an IPv4 address as
# IPv4-mapped IPv6 one (::ffff:10.0.0.1)
sub _is_address_in ($host, $networks) {
  $host =~ s/%.*\z//s;
  my $ipv6   = inet_pton(AF_INET6, $host);
  my $length = length _IPV4_MAPPED_PREFIX;
  return _is_address_in(inet_ntop(AF_INET, substr $ipv6, $length), $networks)
    if defined $ipv6 && substr($ipv6, 0, $length) eq _IPV4_MAPPED_PREFIX;

  for my $network ($networks->@*) {
    my ($family, $address, $prefix_length) = $network->@*;
    my $packed = inet_pton($family, $host) // next;
    my $mask   = pack 'B*', '1' x $prefix_length;
    $mask .= "\0" x (length($packed) - length $mask);
    return !!1 if ($packed & $mask) eq (inet_pton($family, $address) & $mask);
  }
  return !!0;
}

sub _parse_user ($self, $auth) {
  my ($user) = split /:/, $auth, 2;
  return defined $user ? Sentry::Internal::URL::unescape($user) : undef;
}

sub _parse_pass ($self, $auth) {
  my (undef, $pass) = split /:/, $auth, 2;
  return defined $pass ? Sentry::Internal::URL::unescape($pass) : undef;
}

# The project id is the last segment, all digits, the path what comes
# before it. A trailing slash is tolerated, as it always was.
has _path_parts => (
  is      => 'lazy',
  default => sub ($self) {
    my $path = ($self->_url->path // '') =~ s{/\z}{}r;
    my ($prefix, $last) = $path =~ m{\A(.*)/([^/]*)\z}s;
    return [$prefix, $last] if defined $last && $last =~ /\A\d+\z/;
    return [$path, undef];
  }
);

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::DSN - The parts of a Sentry DSN

=head1 SYNOPSIS

  my $dsn = Sentry::DSN->parse('https://key@o1.ingest.sentry.io/42')->value;

  $dsn->host;          # o1.ingest.sentry.io
  $dsn->project_id;    # 42
  $dsn->user;          # key, the public key

=head1 DESCRIPTION

A L<DSN|https://docs.sentry.io/concepts/key-terms/dsn-explainer/> tells the
SDK where to send events: C<{protocol}://{public_key}@{host}{path}/{project_id}>.
L<Sentry::Transport::Http/"new"> takes one.

=head1 METHODS

=head2 parse

  my $dsn = Sentry::DSN->parse($string)->value;

  my $dsn = Sentry::DSN->parse($string)->value_or(sub ($reason, $) {
    die "Not a DSN: $reason\n";
  });

A L<Sentry::Result>: C<value> is the DSN of the string, and dies if the
string is none. C<is_ok> tells whether it is one, C<reason> why not, one of the
constants C<NOT_HTTP>, C<NO_HOST>, C<NO_PUBLIC_KEY> and C<NO_PROJECT_ID>,
and C<value_or> calls the code with the reason instead of dying.

=head2 protocol, host, port, host_port

The scheme in lower case (C<https> or C<http>), the host (an IPv6 address
in brackets), the port (C<undef> if the DSN names none)
and C<host:port> (the host alone without port).

=head2 user, pass

The public key, and the deprecated secret key if any (URL-unescaped).

=head2 path

The path before the project id, e.g. C</sentry> if Sentry runs below
C</sentry>, else C<''>.

=head2 project_id

The project id, the last segment of the path (a trailing slash is
ignored).

=head2 org_id

The organization id of a host like C<o1234.ingest.sentry.io> (sentry.io),
C<undef> for other hosts.

=head2 is_on_private_network

Whether the host is C<localhost> or an IP address of a loopback, private
or link-local network (also IPv4-mapped IPv6 and with zone), i.e. a
local or in-house relay. Host names other than C<localhost> are not
resolved: they are never private.

=head2 is_on_loopback

Whether the host is C<localhost> or a loopback address (C<127.0.0.0/8>,
C<::1>, also IPv4-mapped).

=head2 is_endpoint

  $dsn->is_endpoint('https://o1.ingest.sentry.io/api/42/envelope/');  # true

Whether a URL is one of Sentry's endpoints for the DSN's project: on its
host and port, below C</api/E<lt>project idE<gt>/>. The HTTP client
integrations leave requests to them alone, as the
L<HTTP client spec|https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/>
asks.

=head2 to_string

The DSN as given, secret key included: for the SDK's own processes (see
C<Sentry::Internal::Transport::SenderProcess>), never for events.

=head2 to_public_string

The DSN without the secret key.

=head1 SEE ALSO

L<Sentry::SDK/"dsn">

=cut
