package Sentry::Internal::URL;
use Sentry::Internal::Base -base;

# The parts of a URL, unchanged (still escaped). Parsing never fails: every
# string is a (maybe relative) URL reference.
has [qw(scheme userinfo host port path query fragment)];

# RFC 3986, appendix B
use constant _URL_REFERENCE =>
  qr{\A(?:([^:/?#]+):)?(?://([^/?#]*))?([^?#]*)(?:\?([^#]*))?(?:\#(.*))?\z}s;

# The last @ ends the user info, as in browsers; a bracketed host is an IPv6
# address, whose colons are no port separators
use constant _AUTHORITY => qr{\A(?:(.*)@)?(.*)\z}s;
use constant _HOST_PORT => qr{\A(\[[^\]]*\]|[^:]*)(?::(\d*))?\z}s;

sub parse ($class, $string) {
  my ($scheme, $authority, $path, $query, $fragment)
    = "$string" =~ _URL_REFERENCE;

  my ($userinfo, $host_port)
    = defined $authority ? $authority =~ _AUTHORITY : ();
  my ($host, $port) = defined $host_port ? $host_port =~ _HOST_PORT : ();

  # Invalid, like a port that is no number: kept as is, not dropped
  $host //= $host_port;

  return $class->new(
    scheme   => $scheme,
    userinfo => $userinfo,
    host     => $host,
    port     => (defined $port && length $port ? $port : undef),
    path     => $path,
    query    => $query,
    fragment => $fragment,
  );
}

sub clone ($self, %changes) {
  return ref($self)->new($self->%*, %changes);
}

sub protocol ($self) {
  return lc($self->scheme // '');
}

# Ports of the schemes HTTP clients speak, where the URL names none
use constant _DEFAULT_PORTS => { http => 80, https => 443 };

sub default_port ($self) {
  return _DEFAULT_PORTS->{ $self->protocol };
}

# scheme://host[:port], as one server has one however URLs name it: in
# lower case, without user info and without the port of the scheme
sub origin ($self) {
  my $port = $self->port;
  undef $port if defined $port && $port eq ($self->default_port // '');
  my ($scheme, $host) = ($self->scheme, $self->host);
  return ref($self)->new(
    scheme => defined $scheme ? lc $scheme : undef,
    host   => defined $host   ? lc $host   : undef,
    port   => $port,
  )->to_string;
}

sub host_port ($self) {
  my $host = $self->host // return undef;
  return defined $self->port ? "$host:" . $self->port : $host;
}

sub to_string ($self) {
  my $string = defined $self->scheme ? $self->scheme . ':' : '';
  if (defined $self->host) {
    my $userinfo = $self->userinfo;
    $string
      .= '//' . (defined $userinfo ? "$userinfo@" : '') . $self->host_port;
  }
  $string .= $self->path // '';
  $string .= '?' . $self->query    if defined $self->query;
  $string .= '#' . $self->fragment if defined $self->fragment;
  return $string;
}

# The query with each pair replaced by what $code returns for the pair as
# it is and its unescaped name. Pairs are separated by "&" or, as CGI.pm
# writes them, ";"; the separators stay as they are.
sub map_query_pairs ($self, $code) {
  my $query = $self->query;
  return undef if !defined $query;

  # Pairs at even indices, separators between them
  my @parts = split /([&;])/, $query, -1;
  for my $pair (@parts[grep { $_ % 2 == 0 } 0 .. $#parts]) {
    $pair = $code->($pair, _name_of($pair));
  }
  return join '', @parts;
}

# The unescaped names of the query's pairs
sub query_names ($self) {
  my $query = $self->query // return ();
  return map { _name_of($_) } split /[&;]/, $query, -1;
}

sub _name_of ($pair) {
  return unescape($pair =~ s/=.*//sr =~ tr/+/ /r);
}

sub unescape ($string) {
  return $string =~ s/%([0-9a-fA-F]{2})/chr hex $1/ger;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::URL - Internal: the parts of a URL

=head1 SYNOPSIS

  my $url = Sentry::Internal::URL->parse('https://key@example.com:9000/api/1?a=1#top');
  $url->host_port;                                # example.com:9000
  $url->clone(userinfo => undef)->to_string;      # https://example.com:9000/...

=head1 DESCRIPTION

Internal. Splits a URL into its parts as RFC 3986 does, without changing
them: all parts stay escaped, and C<to_string> joins them unchanged.

=head1 METHODS

=head2 parse

Returns the parts of a URL or relative reference.

=head2 clone

A copy with the given parts replaced.

=head2 protocol

The scheme in lower case, or an empty string.

=head2 default_port

The port of the scheme (80 for C<http>, 443 for C<https>), if known.

=head2 origin

  Sentry::Internal::URL->parse('HTTPS://API.Example.com:443/a')->origin;
  # https://api.example.com

Scheme, host and port: in lower case, without user info and without the
port of the scheme.

=head2 host_port

The host and, if there is one, the port.

=head2 to_string

The URL.

=head2 query_names

  my @names = $url->query_names;

The unescaped names of the pairs of the query, as L</map_query_pairs> passes
them; none without query.

=head2 map_query_pairs

  my $query = $url->map_query_pairs(sub ($pair, $name) { ... });

The query with each of its C<&>- or C<;>-separated pairs replaced by what
the code returns for the pair as it is and its unescaped name; undef
without query.

=head2 unescape

  Sentry::Internal::URL::unescape('a+b%21');    # "a+b!"

Decodes percent escapes to bytes. Only L</map_query_pairs> also decodes C<+>
to a space.

=cut
