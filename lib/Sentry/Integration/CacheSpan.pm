package Sentry::Integration::CacheSpan;
use Sentry::Base;

use Exporter      qw(import);
use List::Util    qw(any);
use Sentry::Scope ();
use Sentry::Util  qw(parameterize_segment);

our @EXPORT_OK = qw(byte_size cache_span_context host_and_port shown_key);

# Spans of cache operations as Sentry's Caches insight reads them, see
# https://develop.sentry.dev/sdk/telemetry/traces/modules/caches/
sub cache_span_context ($op, $keys, %data) {
  my @keys = map { shown_key($_) } $keys->@*;
  return {
    op          => $op,
    description => join(', ', @keys),
    data        => { (@keys ? ('cache.key' => \@keys) : ()), %data },
  };
}

# Keys often hold ids and tokens, e.g. session stores the session id: a
# credential like the session cookie. Unlike sentry-python, the parts of a
# key that look like one become "*" without send_default_pii, as in the
# names of URL transactions.
sub shown_key ($key) {
  return $key
    if !defined $key
    || Sentry::Scope->get_client->get_options->{send_default_pii};
  return join '', map { parameterize_segment($_) } split m{([:/])}, $key, -1;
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

# "host:port" or "[ipv6]:port"; anything else (e.g. a Unix socket) is no
# network address
sub host_and_port ($server) {
  return () if !defined $server || ref $server;
  my ($host, $port) = $server =~ /\A\[?([^\/\[\]]+?)\]?:([0-9]+)\z/
    or return ();
  return ($host, 0+ $port);
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::CacheSpan - Internal: span data of cache and key-value store clients

=head1 DESCRIPTION

Internal helpers of L<Sentry::Integration::Redis> and
L<Sentry::Integration::CacheMemcached>. Not meant to be used directly.

=head1 FUNCTIONS

=head2 shown_key

  my $shown = shown_key('session:3f9a1c2e7b5d4a6f');    # "session:*"

The key as recorded: without C<send_default_pii>, its C<:>- or
C</>-separated parts that look like ids or tokens replaced by C<*>.

=head2 cache_span_context

  my $context = cache_span_context('cache.get', ['user:1', 'user:2'],
    'network.peer.address' => 'cache.example.com');

The span context of a cache operation: the keys as description and
C<cache.key>, plus the given data.

=head2 byte_size

  my $size = byte_size(@values);

The size of the values in bytes, undef if one is a reference.

=head2 host_and_port

  my ($host, $port) = host_and_port('cache.example.com:11211');

The host and port of a server address, nothing for other addresses.

=cut
