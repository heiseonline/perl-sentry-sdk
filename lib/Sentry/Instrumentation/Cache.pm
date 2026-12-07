package Sentry::Instrumentation::Cache;
use Sentry::Internal::Base;

use Exporter                       qw(import);
use List::Util                     qw(any);
use POSIX                          qw(ceil);
use Sentry::Internal::Clock        ();
use Sentry::DataScrubber           ();
use Sentry::Internal::Parameterize qw(parameterize_key);

our @EXPORT_OK = qw(byte_size cache_span_context host_and_port ttl);

# Spans of cache operations as Sentry's Caches insight reads them, see
# https://develop.sentry.dev/sdk/telemetry/traces/modules/caches/. Ids in
# keys only in cache.key: server-side scrubbing does not read span names.
sub cache_span_context ($op, $keys, %data) {
  my $scrubber = Sentry::DataScrubber->from_current_client;
  my @keys     = map { $scrubber->key($_) } $keys->@*;
  return {
    op          => $op,
    description => join(', ', map { parameterize_key($_) } $keys->@*),
    data        => { (@keys ? ('cache.key' => \@keys) : ()), %data },
  };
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

  my $context = cache_span_context('cache.get', ['user:1', 'user:2'],
    'network.peer.address' => 'cache.example.com');

The span context of a cache operation: the keys as C<cache.key> (see
L<Sentry::DataScrubber/"key">) and, with ids and tokens always replaced
by C<*>, as description; plus the given data.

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

=cut
