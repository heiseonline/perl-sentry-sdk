package Sentry::Internal::Transport::Connection;
use Sentry::Internal::Base -base;

use List::Util                qw(any);
use Sentry::Env               ();
use Sentry::Internal::Logger  qw(logger);
use Sentry::Internal::URL     ();
use Sentry::Internal::Process ();

# How the requests to one Sentry get there: through which proxy, trusting
# which certificates. Shared by both senders, so that the path to Sentry
# does not depend on which of them sends.

# The Sentry endpoint; the options as given to init (undef: from the
# environment, empty: none)
has [qw(url http_proxy https_proxy ca_certs)];

has _url => (
  is      => 'lazy',
  default => sub ($self) { Sentry::Internal::URL->parse($self->url) }
);

sub is_https ($self) {
  return $self->_url->protocol eq 'https';
}

# The URL of the HTTP proxy for the requests, if any. An https Sentry is
# reached through https_proxy, else through http_proxy.
# Spec: foundations/transport/#http-proxy
has proxy => (
  is      => 'lazy',
  default => sub ($self) {
    my @candidates = $self->is_https ? qw(https http) : qw(http);
    for my $scheme (@candidates) {
      my $name   = "${scheme}_proxy";
      my $option = $self->$name;
      next if defined $option && $option eq '';

      my $proxy
        = defined $option
        ? _valid_proxy($option, "option $name")
        : $self->_proxy_from_env($scheme);
      return $proxy if defined $proxy;
    }
    return undef;
  }
);

# Like curl and HTTP::Tiny: the environment names the proxy per scheme,
# all_proxy for any. Ignoring the variable of the other scheme keeps an
# environment set up for plain http from catching the https requests.
sub _proxy_from_env ($self, $scheme) {
  return undef if $self->_bypasses_proxy;
  return undef if $scheme ne $self->_url->protocol;

  for my $name (_env_names($scheme), _env_names('all')) {
    my $value = Sentry::Env::get($name) // next;

    my $proxy = _valid_proxy($value, "environment variable $name");
    return $proxy if defined $proxy;
  }
  return undef;
}

# In a CGI request, HTTP_PROXY comes from the client's Proxy header
# (httpoxy). As in HTTP::Tiny, CGI_HTTP_PROXY takes its place, and only the
# lower case name is safe; on Windows not even that, as %ENV ignores case.
sub _env_names ($scheme) {
  return ("${scheme}_proxy", uc "${scheme}_proxy")
    if $scheme ne 'http' || !exists $ENV{REQUEST_METHOD};
  return ($^O eq 'MSWin32' ? () : 'http_proxy'), 'CGI_HTTP_PROXY';
}

sub _bypasses_proxy ($self) {
  my $no_proxy = Sentry::Env::get('no_proxy') // Sentry::Env::get('NO_PROXY')
    // return 0;
  my $host = lc($self->_url->host // '') =~ s/\A\[|\]\z//gr;

  return any {
    my $entry = lc($_) =~ s/\A\.//r =~ s/:\d+\z//r =~ s/\A\[|\]\z//gr;
    $entry eq '*' || $host =~ /(?:\A|\.)\Q$entry\E\z/;
  } grep {length} split /[\s,]+/, $no_proxy;
}

# Only plain http proxies: both senders tunnel https through them. A proxy
# that can't be used is ignored with a warning naming its source, never its
# value, which may hold credentials.
my %Warned;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_WARNINGS,
  __PACKAGE__, sub { %Warned = () });

sub _valid_proxy ($value, $source) {
  my $url
    = Sentry::Internal::URL->parse($value =~ m{://} ? $value : "http://$value");
  my $host = $url->host // '';

  # What HTTP::Tiny takes: a host name or IPv4 address and a port, nothing
  # else (it dies on a path)
  return $url->to_string
    if ($url->protocol // '') eq 'http'
    && length $host
    && $host !~ /:/
    && ($url->port // 1)  =~ /\A\d+\z/
    && ($url->path // '') =~ m{\A/?\z}
    && !defined $url->query
    && !defined $url->fragment;

  logger->warn("Ignoring the proxy of the $source: not an http:// URL",
    __PACKAGE__)
    if !$Warned{$source}++;
  return undef;
}

# Options for IO::Socket::SSL: certificates are always verified, against
# ca_certs or the CAs IO::Socket::SSL uses by default (SSL_CERT_FILE,
# SSL_CERT_DIR, OpenSSL's, finally Mozilla::CA). HTTP::Tiny adds a bundle
# file of its own choice where that is only a directory. None for an http
# Sentry: IO::Socket::SSL costs some MB in every process that loads it.
has ssl_options => (
  is      => 'lazy',
  default => sub ($self) {
    return {} if !$self->is_https;

    require IO::Socket::SSL;
    my $ca_certs = $self->ca_certs;
    return {
      SSL_verify_mode => IO::Socket::SSL::SSL_VERIFY_PEER(),
      defined $ca_certs
      ? (SSL_ca_file => $ca_certs)
      : IO::Socket::SSL::default_ca(),
    };
  }
);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Connection - Internal: proxy and certificates for the requests to Sentry

=head1 DESCRIPTION

Internal. Resolves the proxy (options C<https_proxy> and C<http_proxy>,
else the environment) and the certificates to trust (option C<ca_certs>,
else IO::Socket::SSL's default) for the senders of
L<Sentry::Transport::Http>.

=head2 is_https

Whether the Sentry URL is https.

=head2 proxy

The URL of the proxy, C<undef> for none.

=head2 ssl_options

The options for L<IO::Socket::SSL>, none for an http Sentry.

=cut
