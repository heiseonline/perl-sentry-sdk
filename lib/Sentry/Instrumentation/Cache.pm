package Sentry::Instrumentation::Cache;
use Sentry::Internal::Base;

use Carp                           qw(croak);
use Exporter                       qw(import);
use List::Util                     qw(any);
use POSIX                          qw(ceil);
use Sentry::Internal::Clock        ();
use Sentry::Internal::JSON         qw(false true);
use Sentry::Internal::Parameterize qw(parameterize_key);

our @EXPORT_OK = qw(
  byte_size cache_outcome cache_span_context host_and_port network_peer ttl
);

# The attributes of cache_outcome, and whether they are booleans
my %OUTCOME = (
  hit       => ['cache.hit',       !!1],
  write     => ['cache.write',     !!1],
  item_size => ['cache.item_size', !!0],
  ttl       => ['cache.ttl',       !!0],
);

# Spans of cache operations as Sentry's Caches insight reads them, see
# https://develop.sentry.dev/sdk/telemetry/traces/modules/caches/. Ids in
# keys only in cache.key: server-side scrubbing does not read span names.
sub cache_span_context ($scrubber, $op, $keys, %data) {
  my @keys = map { $scrubber->key($_) } $keys->@*;
  return {
    op          => $op,
    description => join(', ', map { parameterize_key($_) } $keys->@*),
    data        => { (@keys ? ('cache.key' => \@keys) : ()), %data },
  };
}

# What a cache operation did, as attributes; undef stands for unknown and
# is left out
sub cache_outcome (%outcome) {
  my @unknown = sort grep { !$OUTCOME{$_} } keys %outcome;
  croak "Unknown cache outcome: @unknown" if @unknown;
  return
    map { _attribute($OUTCOME{$_}->@*, $outcome{$_}) }
    sort grep { defined $outcome{$_} } keys %outcome;
}

sub _attribute ($name, $is_boolean, $value) {
  return ($name => $value) if !$is_boolean;
  return ($name => $value ? true : false);
}

# The size of the values as stored, in bytes. Unknown (undef) if one is a
# reference, which the client serializes itself.
sub byte_size (@values) {
  return undef if any {ref} @values;

  my $size = 0;
  for my $value (grep {defined} @values) {
    my $octets = $value;
    utf8::encode($octets) if utf8::is_utf8($octets);
    $size += length $octets;
  }
  return $size;
}

# https://getsentry.github.io/sentry-conventions/attributes/cache/#cache-ttl:
# whole seconds from now, rounded up; 0 for an entry that expired already.
# Of an expiry in seconds ($in) or at a Unix time ($at).
sub ttl (%expiry) {
  my $seconds
    = exists $expiry{at}
    ? $expiry{at} - Sentry::Internal::Clock::now()
    : $expiry{in};
  return $seconds > 0 ? ceil($seconds) : 0;
}

# "host:port" or "[ipv6]:port"; anything else (e.g. a Unix socket) is no
# network address
sub host_and_port ($server) {
  return () if !defined $server || ref $server;
  my ($host, $port) = $server =~ /\A\[?([^\/\[\]]+?)\]?:([0-9]+)\z/
    or return ();
  return ($host, 0+ $port);
}

# The cache server as network peer, nothing without host, e.g. for an
# address host_and_port tells nothing of
sub network_peer ($host = undef, $port = undef) {
  return () if !defined $host;
  return (
    'network.peer.address' => $host,
    defined $port ? ('network.peer.port' => $port) : (),
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Cache - Span data of cache and key-value store clients

=head1 DESCRIPTION

Helpers of L<Sentry::Integration::Redis> and
L<Sentry::Integration::CacheMemcached>, for integrations of other libraries alike.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 FUNCTIONS

=head2 cache_span_context

  my $span_context = cache_span_context(
    $instrumentation->scrubber,
    'cache.get', ['user:1', 'user:2'],
    network_peer(host_and_port('cache.example.com:11211'))
  );

The span context of a cache operation: the keys as C<cache.key>,
scrubbed by the scrubber given (see L<Sentry::DataScrubber/"key">) and,
with ids and tokens always replaced by C<*>, as description; plus the given
data.

=head2 cache_outcome

  $instrumentation->set_attributes($span,
    { cache_outcome(hit => !!@values, item_size => byte_size(@values)) });

What the operation did, as the attributes of the
L<Caches module|https://develop.sentry.dev/sdk/telemetry/traces/modules/caches/>:
C<hit> (C<cache.hit>) and C<write> (C<cache.write>) as booleans,
C<item_size> (C<cache.item_size>) and C<ttl> (C<cache.ttl>) as given.
What is C<undef> is unknown and left out; other names die.

=head2 byte_size

  my $size = byte_size(@values);

The size of the values in bytes, undef if one is a reference.

=head2 ttl

  my $seconds = ttl(in => 1.5);           # 2
  my $seconds = ttl(at => time + 60);     # 60

The C<cache.ttl> of an expiry in or at seconds: whole seconds from now,
rounded up, 0 if it is past.

=head2 host_and_port

  my ($host, $port) = host_and_port('cache.example.com:11211');

The host and port of a server address, nothing for other addresses.

=head2 network_peer

  my %data = network_peer(host_and_port($server));

C<network.peer.address> and C<network.peer.port> of a host and port,
nothing without host (e.g. for a Unix socket, of which L</host_and_port>
tells nothing).

=cut
