package Sentry::DSN;
use Sentry::Base -base;

use Sentry::URL ();

has _url     => undef;
has protocol => sub ($self) { $self->_url->protocol };
has user     => sub ($self) { $self->_parse_user($self->_url->userinfo // '') };
has pass     => sub ($self) { $self->_parse_pass($self->_url->userinfo // '') };
has host       => sub ($self) { $self->_url->host };
has port       => sub ($self) { $self->_url->port };
has path       => sub ($self) { $self->_path_parts->[0] };
has project_id => sub ($self) { $self->_path_parts->[1] };
has host_port  => sub ($self) { $self->_url->host_port };

# Sentry's SaaS hosts name the organization: o123.ingest.sentry.io
has org_id => sub ($self) { ($self->host // '') =~ /\Ao(\d+)\./ ? $1 : undef };

sub parse ($package, $url) {
  return $url && Sentry::DSN->new(_url => Sentry::URL->parse($url));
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

sub _parse_user ($self, $auth) {
  my ($user) = split /:/, $auth, 2;
  return defined $user ? Sentry::URL::unescape($user) : undef;
}

sub _parse_pass ($self, $auth) {
  my (undef, $pass) = split /:/, $auth, 2;
  return defined $pass ? Sentry::URL::unescape($pass) : undef;
}

# Like sentry-python: the project id is the last segment, all digits, the
# path what comes before it. Unlike there, a trailing slash is tolerated, as
# it always was.
has _path_parts => sub ($self) {
  my $path = ($self->_url->path // '') =~ s{/\z}{}r;
  my ($prefix, $last) = $path =~ m{\A(.*)/([^/]*)\z}s;
  return [$prefix, $last] if defined $last && $last =~ /\A\d+\z/;
  return [$path, undef];
};

1;

=encoding utf8

=head1 NAME

Sentry::DSN - The parts of a Sentry DSN

=head1 SYNOPSIS

  my $dsn = Sentry::DSN->parse('https://key@o1.ingest.sentry.io/42');

  $dsn->host;          # o1.ingest.sentry.io
  $dsn->project_id;    # 42
  $dsn->user;          # key, the public key

=head1 DESCRIPTION

A L<DSN|https://docs.sentry.io/concepts/key-terms/dsn-explainer/> tells the
SDK where to send events: C<{protocol}://{public_key}@{host}{path}/{project_id}>.
L<Sentry::Transport::Http/"new"> takes one.

=head1 METHODS

=head2 parse

  my $dsn = Sentry::DSN->parse($string);

The DSN of the string; the string itself if it is false (C<undef>, empty).
Does not validate it; L<Sentry::SDK/"init"> does.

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

The project id, the last segment of the path if it is a number (a
trailing slash is ignored), else C<undef>.

=head2 org_id

The organization id of a host like C<o1234.ingest.sentry.io> (sentry.io),
C<undef> for other hosts.

=head2 to_string

The DSN as given, secret key included: for the SDK's own processes (see
L<Sentry::Transport::SenderProcess>), never for events.

=head2 to_public_string

The DSN without the secret key.

=head1 SEE ALSO

L<Sentry::SDK/"dsn">

=cut
