package Sentry::Integration::CacheMemcached;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation::Cache
  qw(byte_size cache_span_context host_and_port ttl);
use Sentry::Instrumentation::Local qw(local_value);
use Storable                       ();
use Sentry::Internal::JSON         qw(false true);

Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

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

# Methods whose third argument is the expiry
my %EXPIRES = map { $_ => 1 } qw(set add replace);

# Memcached takes expiry times beyond 30 days as Unix time
use constant _MAX_RELATIVE_EXPIRY => 30 * 24 * 60 * 60;

# Set while an operation is recorded: get calls get_multi
our $In_operation;    ## no critic (Variables::ProhibitPackageVars)

sub origin ($self) {'auto.cache.memcached'}

sub install ($self) {
  for my $method (sort keys %OP) {
    $self->patch(
      'Cache::Memcached',
      'Cache::Memcached',
      $method,
      {
        before => sub ($integration, $context, $memd, @args) {
          return if $In_operation;
          return $integration->_start($integration->instrumentation($context),
            $method, $memd, \@args);
        },
        after   => \&_record,
        finally => sub ($integration, $context, $state, $outcome) {
          $state->{instrumentation}->end_span($state->{span}, $outcome);
        },

        # Cache::Memcached returns one value in any context. Called in void
        # context, its result still tells whether there was a hit or a write.
        scalar_in_void => 1,
      }
    );
  }
  return;
}

sub _start ($self, $instrumentation, $method, $memd, $args) {
  my $nested = local_value(\$In_operation, 1);
  my $span_context
    = _span_context($instrumentation->scrubber, $method, $memd, $args);
  return {
    instrumentation => $instrumentation,
    method          => $method,
    args            => $args,
    key             => $span_context->{data}{'cache.key'},
    nested          => $nested,
    span            => $instrumentation->start_span($span_context),
  };
}

sub _record ($self, $context, $state, $outcome) {
  my ($instrumentation, $span, $method)
    = $state->@{qw(instrumentation span method)};
  my $recorded = $span && $span->is_recording;
  my %outcome
    = $outcome->has_returned
    ? _outcome($method, $state->{args}, $outcome->value, $recorded)
    : ();
  $instrumentation->set_attributes($span, \%outcome);

  $instrumentation->add_breadcrumb({
    type     => 'query',
    category => 'memcached',
    message  => join(' ', $method, ($state->{key} // [])->@*),
    data     => {
      map  { $_ => $outcome{$_} }
      grep { exists $outcome{$_} } qw(cache.hit cache.write)
    },
  })
    if $self->breadcrumbs;
  return;
}

sub _span_context ($scrubber, $method, $memd, $args) {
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
    $scrubber,
    $OP{$method},
    [map { ref $_ ? $_->[1] : $_ } grep {defined} @keys],
    defined $host
    ? ('network.peer.address' => $host, 'network.peer.port' => $port)
    : (),
  );
  $context->{description} ||= $method;
  return $context;
}

# What the result tells about the operation; the size and time to live
# only for a recorded span, as references are frozen again for their size
sub _outcome ($method, $args, $result, $recorded) {
  if ($OP{$method} eq 'cache.get') {
    my @values = grep {defined}
      $method eq 'get_multi' ? values(($result // {})->%*) : $result;
    my $size = $recorded && @values ? _stored_size(@values) : undef;
    return (
      'cache.hit' => @values ? true : false,
      defined $size ? ('cache.item_size' => $size) : (),
    );
  }

  my $written = $COUNTER{$method}                   ? defined $result : $result;
  my $value   = $recorded && $STORES_VALUE{$method} ? $args->[1]      : undef;
  my $size    = defined $value                 ? _stored_size($value) : undef;
  my $ttl     = $recorded && $EXPIRES{$method} ? _ttl($args->[2])     : undef;
  return (
    'cache.write' => $written ? true : false,
    defined $size ? ('cache.item_size' => $size) : (),
    defined $ttl  ? ('cache.ttl' => $ttl)        : (),
  );
}

# The client stores references frozen by Storable
sub _stored_size (@values) {
  return byte_size(map { ref ? _frozen($_) : $_ } @values);
}

sub _frozen ($value) {
  local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
  return eval { Storable::nfreeze($value) } // $value;
}

# As the client sends it, a whole number: 0 never expires, a negative one
# has expired
sub _ttl ($exptime) {
  my $seconds = int($exptime || 0);
  return undef if !$seconds;
  return ttl(
    $seconds > _MAX_RELATIVE_EXPIRY ? (at => $seconds) : (in => $seconds));
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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
bytes of the value read on a hit or written, references frozen by
L<Storable> as the client stores them. Writes with an expiry (C<set>,
C<add>, C<replace>) carry C<cache.ttl>, its seconds from the write; an
expiry beyond 30 days is a Unix time to Memcached, a negative one has
expired (0). With a single server, spans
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
