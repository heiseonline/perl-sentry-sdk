package Sentry::Integration::CacheMemcached;
use Sentry::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation qw(guarded);

use Sentry::Instrumentation::Cache
  qw(byte_size cache_span_context host_and_port);
use Sentry::JSON qw(false true);

Sentry::Base::hide_from_carp(__PACKAGE__);

# Spans for Sentry's Caches insight, see
# https://develop.sentry.dev/sdk/telemetry/traces/modules/caches/
my %OP = (
  get       => 'cache.get',
  get_multi => 'cache.get',
  (map { $_ => 'cache.put' } qw(set add replace append prepend incr decr)),
  (map { $_ => 'cache.remove' } qw(delete remove)),
  flush_all => 'cache.flush',
);

# Methods returning the new value, undef if there was none
my %COUNTER = map { $_ => 1 } qw(incr decr);

# Methods storing their second argument
my %STORES_VALUE = map { $_ => 1 } qw(set add replace append prepend);

# Set while an operation is recorded: get calls get_multi. Dynamically
# scoped, so that it is reset however the operation ends.
our $In_operation;    ## no critic (Variables::ProhibitPackageVars)

sub origin ($self) {'auto.cache.memcached'}

sub install ($self) {
  for my $method (sort keys %OP) {
    $self->patch(
      'Cache::Memcached',
      'Cache::Memcached',
      $method,
      sub ($integration, $orig, $memd, @args) {
        return $orig->($memd, @args) if $In_operation;
        local $In_operation = 1;    ## no critic (Variables::ProhibitLocalVars)
        return $integration->_record($method, $memd, \@args,
          sub ($span) { $orig->($memd, @args) });
      }
    );
  }
  return;
}

sub _record ($self, $method, $memd, $args, $call) {
  my $context = guarded(sub { _span_context($method, $memd, $args) })
    or return $call->(undef);

  # Cache::Memcached returns one value in any context. Called in void
  # context, its result still tells whether there was a hit or a write.
  my $result = $self->instrumentation->in_span(
    $context, $call,
    sub ($span, $error, @result) {
      my %outcome
        = defined $error ? () : _outcome($method, $args, $result[0]);
      $self->instrumentation->set_attributes($span, \%outcome);

      $self->instrumentation->add_breadcrumb({
        type     => 'query',
        category => 'memcached',
        message  =>
          join(' ', $method, ($context->{data}{'cache.key'} // [])->@*),
        data => {
          map  { $_ => $outcome{$_} }
          grep { exists $outcome{$_} } qw(cache.hit cache.write)
        },
      })
        if $self->breadcrumbs;
    }
  );
  return $result;
}

sub _span_context ($method, $memd, $args) {
  my @keys
    = $method eq 'flush_all' ? ()
    : $method eq 'get_multi' ? $args->@*
    :                          $args->[0];

  # With several servers, the key decides which one is asked
  my $servers = $memd->{servers};
  my ($server)
    = ref $servers eq 'ARRAY' && $servers->@* == 1 ? $servers->[0] : ();
  my ($host, $port) = host_and_port(ref $server ? $server->[0] : $server);

  my $context = cache_span_context(
    $OP{$method},
    [map { ref $_ ? $_->[1] : $_ } grep {defined} @keys],
    defined $host
    ? ('network.peer.address' => $host, 'network.peer.port' => $port)
    : (),
  );
  $context->{description} ||= $method;
  return $context;
}

# What the result tells about the operation
sub _outcome ($method, $args, $result) {
  if ($OP{$method} eq 'cache.get') {
    my @values = grep {defined}
      $method eq 'get_multi' ? values(($result // {})->%*) : $result;
    my $size = byte_size(@values);
    return (
      'cache.hit' => @values ? true : false,
      @values && defined $size ? ('cache.item_size' => $size) : (),
    );
  }

  my $written = $COUNTER{$method}      ? defined $result   : $result;
  my $value   = $STORES_VALUE{$method} ? $args->[1]        : undef;
  my $size    = defined $value         ? byte_size($value) : undef;
  return (
    'cache.write' => $written ? true : false,
    defined $size ? ('cache.item_size' => $size) : (),
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::CacheMemcached - Spans and breadcrumbs for Cache::Memcached

=head1 DESCRIPTION

Enabled by default. Records the operations of L<Cache::Memcached> as spans
for Sentry's Caches insight and breadcrumbs (category C<memcached>):

=over

=item C<cache.get>

C<get> and C<get_multi> (one span for all keys), with C<cache.hit> (any
key found) and C<cache.item_size>.

=item C<cache.put>

C<set>, C<add>, C<replace>, C<append>, C<prepend>, C<incr> and C<decr>,
with C<cache.write> (whether the server stored it) and, if a value is
given, C<cache.item_size>.

=item C<cache.remove>

C<delete> (and its alias C<remove>), with C<cache.write>.

=item C<cache.flush>

C<flush_all>, with C<cache.write>.

=back

The name of the span and C<cache.key> are the keys, without the client's
namespace; values are never recorded. The parts of keys that look like ids
or tokens (e.g. session ids) are replaced by C<*>: in the name always, as
span names are not scrubbed on the server, in C<cache.key> without
L<Sentry::SDK/send_default_pii>.
Failed operations (the client died) get status C<error> and
neither C<cache.hit> nor C<cache.write>. C<cache.item_size> is the size in
bytes of plain values; references, which
the client serializes itself, have no size. With a single server, spans
carry its C<network.peer.address> and C<network.peer.port>.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.cache.memcached> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
