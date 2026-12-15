package Sentry::Integration::Redis;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation qw(guarded);
use Sentry::Internal::SpanStatus ();

use Hash::Util::FieldHash qw(fieldhash);
use List::Util qw(any min);
use Sentry::Instrumentation::Cache qw(
  byte_size cache_outcome cache_span_context host_and_port network_peer ttl
);
use Sentry::Internal::DataScrubber::Filtered qw(FILTERED);
use Sentry::Internal::Clock ();
use Sentry::Internal::Guard ();
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::Phases ();
use Sentry::Internal::Parameterize qw(parameterize_key);

# Its wrappers sit between the application and Redis: croak of the client
# reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin($self) {
  'auto.db.redis';
}

sub instrumentation_class($class) {
  'Sentry::Instrumentation::Db';
}

# Keys starting with one of these are cache entries: their GET, MGET, SET,
# SETEX, PSETEX, DEL and UNLINK get a span for Sentry's Caches insight as
# well
has cache_prefixes => (is => 'lazy', default => sub { [] });

# Spans name the command with its key, never the values, which may be
# anything the application stores
use constant _MAX_ARGS => 10;

# Commands whose first argument is no key, but a credential
my %SECRET_ARGS = map { $_ => true } qw(AUTH);

# Commands whose first argument is a subcommand, e.g. OBJECT ENCODING key
my %CONTAINER = map { $_ => true } qw(
  ACL CLIENT CLUSTER COMMAND CONFIG FUNCTION LATENCY MEMORY MODULE OBJECT PUBSUB
  SCRIPT SLOWLOG XGROUP XINFO
);

# Commands whose arguments are all keys
my %MULTI_KEY = map { $_ => true } qw(DEL MGET TOUCH UNLINK);

my %CACHE_OP = (
  GET => 'cache.get',
  MGET => 'cache.get',
  SET => 'cache.put',
  SETEX => 'cache.put',
  PSETEX => 'cache.put',
  DEL => 'cache.remove',
  UNLINK => 'cache.remove',
);

# The value of SET key value [options], SETEX key seconds value and PSETEX
# key milliseconds value
my %VALUE_INDEX = (SET => 1, SETEX => 2, PSETEX => 2);

# The expiry options of SET, as ttl() of Sentry::Instrumentation::Cache
# takes them
my %SET_EXPIRY = (
  EX => sub ($n) { (in => $n) },
  PX => sub ($n) {
    (in => Sentry::Internal::Clock::seconds_of_milliseconds($n));
  },
  EXAT => sub ($n) { (at => $n) },
  PXAT => sub ($n) {
    (at => Sentry::Internal::Clock::seconds_of_milliseconds($n));
  },
);

# Redis::Fast keeps the server in C; it is recorded when the client sets it
fieldhash my %Fast_server;

# What differs between the clients: where they keep the connection, and how
# a synchronous call returns the reply and errors
my %CLIENT = (
  Redis => {
    server => sub ($redis) { $redis->{server} },
    database => sub ($redis) { $redis->{current_database} },

    # Dies on errors; in list context, array replies come as list
    reply => sub ($command, $want, @result) {
      return ($want && $command eq 'MGET' ? [@result] : $result[0], undef);
    },
  },
  'Redis::Fast' => {
    server => sub ($redis) { $Fast_server{$redis} },

    # Kept in C; __get_data is the only way to it (see compatibility)
    database => sub ($redis) { $redis->__get_data->{current_database} },
    reply => sub ($command, $want, @result) { @result[0, 1] },
  },
);

# Redis returns its reply alike in void and scalar context; without it, the
# cache span could not tell whether it hit or wrote
use constant _COMMAND_PHASES => {
  arguments => \&_with_reply_callback,
  after => \&_record_reply,
  finally => \&_end_spans,
  scalar_in_void => true,
};

sub install($self) {
  for my $client (sort keys %CLIENT) {
    # Redis passes the method name (client_setname), Redis::Fast the words
    # of the command (CLIENT, SETNAME)
    $self->patch($client, $client, '__std_cmd', {
      before => sub ($integration, $context, $redis, $command, @args) {
        my $cb = _callback(\@args);
        my ($name, @words) = split /_/, uc $command;
        return $integration->_start_command(
          $context,
          $client,
          $redis,
          $name,
          [@words, @args],
          $cb,
        );
      },
      _COMMAND_PHASES->%*,
    });

    # Not sent via __std_cmd
    for my $method (qw(info keys)) {
      $self->patch($client, $client, $method, {
        before => sub ($integration, $context, $redis, @args) {
          my $cb = _callback(\@args);
          return $integration->_start_command(
            $context,
            $client,
            $redis,
            uc $method,
            \@args,
            $cb,
            \&_dies_on_error,
          );
        },
        _COMMAND_PHASES->%*,
      });
    }
  }

  # Recorded also without client, as connections are usually made before
  Sentry::Instrumentation::Patcher::when_loaded('Redis::Fast' => sub {
    return if $self->is_disabled;
    # Not by patch, whose phases run only with a client
    Sentry::Instrumentation::Patcher::around(
      'Redis::Fast',
      '__connection_info',
      Sentry::Internal::Phases->new(
        ref $self,
        ref($self) . ' Redis::Fast::__connection_info',
        {
          before => sub ($, $, $redis, @args) {
            $Fast_server{$redis} = join ':', @args[0, 1];
            return;
          },
        },
      )->wrapper($self),
      ref $self,
    );
  });

  return;
}

sub compatibility($self, $module) {
  return Sentry::Integration::Base::COMPATIBLE if $module ne 'Redis::Fast';
  return Sentry::Integration::Base::requires_api([
    'Redis::Fast',
    qw(__connection_info __get_data),
  ]);
}

# keys and info of both clients die on errors and return their own values
sub _dies_on_error($command, $want, @result) {
  return (undef, undef);
}

# Callbacks make a command non-blocking: the reply is read later, e.g. by
# wait_all_responses
sub _callback($args) {
  return $args->@* && ref $args->[-1] eq 'CODE' ? pop $args->@* : undef;
}

# The state of a command recorded with spans: those of a non-blocking one
# end in its callback
sub _start_command(
  $self,
  $context,
  $client,
  $redis,
  $name,
  $args,
  $cb,
  $reply_of = $CLIENT{$client}{reply},
) {
  my $db = $self->instrumentation($context);
  my @cached = $self->_cached_keys($name, $args);
  my $parent = $db->recording_parent(@cached ? 2 : 1);

  # Commands may be sent by the thousand: described only for what records
  # them
  return if !$parent && !$self->breadcrumbs;
  my $command = $self->_describe(
    $db,
    $client,
    $redis,
    $name,
    $args,
    $parent ? \@cached : undef,
  );
  $db->add_breadcrumb({
    type => 'query',
    category => 'redis',
    message => $command->{query},
    data => { 'db.operation.name' => $command->{name} },
    $command->{parameterized}
      ? (parameterized => { message => $command->{query} })
      : (),
  }) if $self->breadcrumbs;
  return if !$parent;

  return { on_reply => $self->_start($db, $command, $parent, $cb) } if $cb;

  my $cache_span =
    $command->{cache} && $db->start_child_span($parent, $command->{cache});
  return {
    db => $db,
    command => $command,
    reply_of => $reply_of,
    cache_span => $cache_span,
    db_span => $db->start_child_span($cache_span || $parent, $command->{db}),
  };
}

sub _with_reply_callback($self, $context, $state, @args) {
  return @args if !$state->{on_reply};
  return (@args[0 .. $#args - 1], $state->{on_reply});
}

# A blocking command
sub _record_reply($self, $context, $state, $outcome) {
  return if $state->{on_reply};
  my ($command, $cache_span, $db_span) =
    $state->@{qw(command cache_span db_span)};
  my ($reply, $reply_error) =
    $state->{reply_of}->($command->{name}, $outcome->want, $outcome->result);
  for my $span (grep { defined } $db_span, $cache_span) {
    $span->set_status(Sentry::Internal::SpanStatus::ERROR)
      if defined $reply_error;
  }
  _set_cache_data(
    $cache_span,
    $command->{name},
    $command->{args},
    !$outcome->has_returned || defined $reply_error,
    $reply,
  ) if $cache_span;
  return;
}

sub _end_spans($self, $context, $state, $outcome) {
  return if $state->{on_reply};
  $state->{db}->end_span($_, $outcome)
    for grep { defined } $state->@{qw(db_span cache_span)};
  return;
}

# A non-blocking command: its spans end when the reply arrives. Returns
# the callback ending them.
sub _start($self, $db, $command, $parent, $cb) {
  my $cache_span =
    $command->{cache} && $db->start_child_span($parent, $command->{cache});
  my $db_span = $db->start_child_span($cache_span || $parent, $command->{db});

  my $finish = sub ($failed, $reply = undef) {
    _set_cache_data(
      $cache_span,
      $command->{name},
      $command->{args},
      $failed,
      $reply,
    ) if $cache_span;
    for my $span (grep { defined } $db_span, $cache_span) {
      $span->set_status(Sentry::Internal::SpanStatus::ERROR) if $failed;
      $span->end;
    }
  };
  my $unanswered = Sentry::Internal::Guard->new(sub (@) { $finish->(1) });
  return sub (@reply) {
    my ($reply, $error) = @reply;
    $unanswered->dismiss;
    guarded(sub { $finish->(defined $error, $reply) });
    return $cb->(@reply);
  };
}

# The keys of a command of the cache, if one of them has a prefix of
# cache_prefixes: it gets a cache span
sub _cached_keys($self, $name, $args) {
  return if !$CACHE_OP{$name};
  my @keys = $MULTI_KEY{$name} ? $args->@* : $args->[0];
  my $prefixes = $self->cache_prefixes;
  return @keys if any {
    my $key = $_;
    defined $key && any { index($key, $_) == 0 } $prefixes->@*;
  } @keys;
  return;
}

# The command's name, arguments and description, and the span contexts if
# it gets spans: then $cached holds the keys of its cache span (see
# _cached_keys), if any
sub _describe($self, $db, $client, $redis, $name, $args, $cached) {
  if ($CONTAINER{$name} && $args->@*) {
    my ($subcommand, @rest) = $args->@*;
    ($name, $args) = ("$name " . uc($subcommand // ''), \@rest);
  }
  # Without send_default_pii, the query is parameterized and not scrubbed:
  # Spec: foundations/data-scrubbing/#parameterization-in-the-sdk
  my $parameterized = _safe_command($name, $args, \&parameterize_key);
  my $as_is = !$db->context->options->send_default_pii;
  my $query = $as_is
    ? $parameterized
    : _safe_command($name, $args, sub ($key) { $key });
  my %command = (
    name => $name,
    args => $args,
    query => $query,
    parameterized => $as_is,
  );
  return \%command if !$cached;
  my %text = ('db.query.text' => $query);

  my ($host, $port) = host_and_port($CLIENT{$client}{server}->($redis));
  my $database = $CLIENT{$client}{database}->($redis) // 0;
  $command{db} = {
    op => 'db.query',
    description => $parameterized,
    data => {
      $db->span_data(
        system => 'redis',
        driver => $client,
        operation => $name,
        namespace => $database,
        address => $host,
        port => $port,
      )->%*,
      $as_is ? () : %text,
    },
    parameterized => $as_is ? \%text : {},
  };

  $command{cache} = {
    cache_span_context(
      $db->scrubber,
      $CACHE_OP{$name},
      $cached,
      $as_is ? () : %text,
      network_peer($host, $port),
    )->%*,
    parameterized => $as_is ? \%text : {},
  } if $cached->@*;

  return \%command;
}

# As shown in Sentry: the key as $shown->($key), but neither values nor
# credentials
sub _safe_command($name, $args, $shown) {
  my $count = min(scalar $args->@*, _MAX_ARGS);
  return join ' ',
    $name,
    map {
      $_ == 0 && !$SECRET_ARGS{$name}
        ? "'" . ($shown->($args->[0]) // '') . "'"
        : FILTERED
    } 0 .. $count - 1;
}

# Failed commands tell nothing about the cache: a hit rate counting them as
# misses would be wrong
sub _set_cache_data($span, $name, $args, $failed, $reply) {
  return if $failed;
  $span->set_attributes({ _cache_outcome($name, $args, $reply) });
  return;
}

sub _cache_outcome($name, $args, $reply) {
  my $op = $CACHE_OP{$name};
  if ($op eq 'cache.get') {
    my @values = grep { defined } $name eq 'MGET' ? ($reply // [])->@* : $reply;
    return cache_outcome(
      hit => !!@values,
      item_size => @values ? byte_size(@values) : undef,
    );
  }
  return cache_outcome(write => !!$reply) if $op ne 'cache.put';
  my $value = $args->[$VALUE_INDEX{$name}];
  return cache_outcome(
    write => _written($name, $args, $reply),
    item_size => defined $value ? byte_size($value) : undef,
    ttl => _ttl($name, $args),
  );
}

# Of the expiry a write sets; none for a key that never expires or keeps
# its time to live (KEEPTTL)
sub _ttl($name, $args) {
  my $number = qr/\A[0-9]+\z/;
  if ($name eq 'SET') {
    for my $i (2 .. $#$args - 1) {
      my $expiry = $SET_EXPIRY{uc($args->[$i] // '')} or next;
      my $n = $args->[$i + 1];
      return defined $n && $n =~ $number ? ttl($expiry->($n)) : undef;
    }
    return undef;
  }
  my $n = $args->[1]; # SETEX and PSETEX: key, time, value
  return undef if !defined $n || $n !~ $number;
  return ttl(
    in => $name eq 'PSETEX'
      ? Sentry::Internal::Clock::seconds_of_milliseconds($n)
      : $n,
  );
}

# SET with NX or XX replies nil if it did not write; with GET, it replies the
# old value instead, which tells nothing then
sub _written($name, $args, $reply) {
  return true if $name ne 'SET';
  my %options = map { (uc($_ // '') => true) } $args->@[2 .. $#$args];
  return true if !$options{NX} && !$options{XX};
  return undef if $options{GET};
  return defined $reply;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Redis - Spans and breadcrumbs for Redis commands

=head1 SYNOPSIS

  use Sentry::Integration::Redis;

  Sentry::SDK->init({
    integrations => [
      Sentry::Integration::Redis->new(cache_prefixes => ['cache:']),
    ],
  });

=head1 DESCRIPTION

Enabled by default. Records every command sent by L<Redis> or
L<Redis::Fast> as span (op C<db.query>, C<db.system.name> C<redis>) and
breadcrumb (category C<redis>). The span is named after the command with
its first argument, usually the key; further arguments, i.e. values, are replaced by C<[Filtered]>, as are
the arguments of C<AUTH>. In the name, the parts of the key that look like
ids or tokens (e.g. session ids) are replaced by C<*>, as span names are
not scrubbed on the server (see
L<https://develop.sentry.dev/sdk/foundations/data-scrubbing/#fields-without-server-side-scrubbing>);
C<db.query.text> and the breadcrumb are the same text, with
L<Sentry::SDK/send_default_pii> with the key as it is. Commands with a
subcommand count it to the command, e.g. C<OBJECT ENCODING 'user:*'>.
Spans carry the attributes C<db.system.name> (C<redis>), C<db.driver.name>
(the client class), C<db.operation.name> (the command), C<db.namespace>
(the database index), C<db.query.text> and C<server.address> and
C<server.port> of TCP connections; cache spans C<db.query.text> as well.
Breadcrumbs carry C<db.operation.name>. Failed commands get the status
C<error>.

Commands with a callback (pipelining) are recorded as well: their spans end
when the reply has been read, e.g. by C<wait_all_responses>. Each command
is sent right away, so every command has a span of its own, also inside
C<MULTI> ... C<EXEC>.

Subscriptions (C<subscribe>, C<psubscribe>, C<wait_for_messages>) are not
recorded.

The integration relies on internals of the clients (C<__std_cmd>, and of
Redis::Fast also C<__connection_info> and C<__get_data>). If a release
lacks them, it warns and disables itself, for both clients.

=head1 ATTRIBUTES

See also L<Sentry::Integration::Base/"ATTRIBUTES">.

=head2 cache_prefixes

  Sentry::Integration::Redis->new(cache_prefixes => ['cache:', 'session:']);

Redis used as cache: commands on keys starting with one of these prefixes
get a span for Sentry's Caches insight as well, around their C<db.query>
span: C<cache.get> for C<GET> and C<MGET> (with C<cache.hit> and
C<cache.item_size>), C<cache.put> for C<SET>, C<SETEX> and C<PSETEX> (with
C<cache.write>, C<cache.item_size> and, if they set an expiry,
C<cache.ttl>: seconds from the write, rounded up, also of C<EXAT> and
C<PXAT>; none with C<KEEPTTL>), C<cache.remove> for C<DEL> and
C<UNLINK> (with C<cache.write>). Their name and C<cache.key> are
the keys. Failed commands record neither C<cache.hit> nor C<cache.write>,
and C<SET> with C<NX> or C<XX> and C<GET> no C<cache.write>, as its reply
does not tell. An array reference; default: none.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head2 compatibility

See L<Sentry::Integration::Base/"compatibility">: relies on
C<__connection_info> and C<__get_data> of L<Redis::Fast>.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.redis> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
