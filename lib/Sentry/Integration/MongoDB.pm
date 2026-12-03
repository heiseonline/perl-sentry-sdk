package Sentry::Integration::MongoDB;
use Sentry::Base 'Sentry::Integration::Base';

use List::Util                   qw(any);
use Scalar::Util                 qw(blessed);
use Sentry::Integration::Patcher ();
use Sentry::JSON                 qw(encode_json);
use Sentry::Scope                ();

# Spans for the commands of the official driver, from its command
# monitoring events, like sentry-python's PyMongo integration

sub origin ($self) {'auto.db.mongodb'}

# Command fields shown also without send_default_pii, as sentry-python:
# names of collections and indexes, options
my %SAFE_FIELDS = map { ($_ => 1) } qw(
  insert ordered find limit singleBatch aggregate createIndexes indexes
  delete findAndModify renameCollection to drop
);

# Documents whose fields are shown, but not their values
my %DOCUMENT_FIELDS = map { ($_ => 1) } qw(filter query update);

# Fields of the protocol, no part of the command
my %PROTOCOL_FIELDS = map { ($_ => 1) } qw($db $clusterTime $signature);

# Commands of the driver itself, not of the application: the handshake
# and heartbeats of server monitoring (hello, isMaster in any case), and
# authentication. The command monitoring spec keeps them from listeners;
# this driver does not.
my %DRIVER_COMMANDS = map { ($_ => 1) } qw(
  hello ismaster authenticate saslstart saslcontinue getnonce
);

# The field naming the collection a command works on: mostly the command
# itself
my %COLLECTION_FIELD = (
  (
    map { ($_ => $_) }
      qw(
      aggregate collMod collStats count create createIndexes delete distinct
      drop dropIndexes find findAndModify insert killCursors listIndexes
      mapReduce update validate
      )
  ),
  getMore => 'collection',
);

use constant _MASKED => '"%s"';

sub install ($self) {
  my $class = ref $self;

  # The callback is a constructor argument: every client gets one, also
  # those made before init; whether to record is decided per command.
  # BUILD runs for clients of subclasses as well.
  Sentry::Integration::Patcher::when_loaded(
    'MongoDB::MongoClient' => sub {
      return if $self->is_disabled;
      my $problem = Sentry::Integration::Base::missing_api(
        ['MongoDB::MongoClient', qw(BUILD monitoring_callback)]);
      return $self->disable($problem) if defined $problem;

      Sentry::Integration::Patcher::around(
        'MongoDB::MongoClient',
        'BUILD',
        sub ($orig, $client, @args) {
          Sentry::Integration::Base::guarded(sub {
            $client->{monitoring_callback}
              = _monitor($class, $client->{monitoring_callback});
          });
          return $orig->($client, @args);
        },
        $class
      );
      $self->activate;
    }
  );
  return;
}

# The callback of a client: records its commands, then passes the events
# on to the application's callback, if any
sub _monitor ($class, $callback) {
  my %spans;    # of the commands sent, by request id
  return sub ($event) {
    Sentry::Integration::Base::guarded(sub {
      my $integration = !$class->is_disabled
        && Sentry::Scope->get_client->get_integration($class);
      $integration->_on_event(\%spans, $event) if $integration;
    });
    return $callback ? $callback->($event) : ();
  };
}

sub _on_event ($self, $spans, $event) {
  my $type = $event->{type} // '';
  if ($type eq 'command_started') {
    $self->_started($spans, $event);
  } elsif ($type eq 'command_succeeded' || $type eq 'command_failed') {
    my $span = delete $spans->{ $event->{requestId} // '' } or return;
    $span->status($type eq 'command_failed' ? 'internal_error' : 'ok');
    $self->add_query_source($span);
    $span->finish;
  }
  return;
}

sub _started ($self, $spans, $event) {
  my $name = $event->{commandName} // '';
  return if $DRIVER_COMMANDS{ lc $name };

  my @command
    = grep { !$PROTOCOL_FIELDS{ $_->[0] } } _fields($event->{command});
  my $collection = _collection($name, @command);
  my ($host, $port)
    = ($event->{connectionId} // '') =~ /\A\[?(.*?)\]?:([0-9]+)\z/;

  # The driver redacts commands of user management to an empty one
  my $description = @command ? _json_command(\@command) : $name;
  my %data        = (
    'db.system.name'    => 'mongodb',
    'db.driver.name'    => 'MongoDB',
    'db.operation.name' => $name,
    'db.query.text'     => $description,
    defined $event->{databaseName}
    ? ('db.namespace' => $event->{databaseName})
    : (), defined $collection ? ('db.collection.name' => $collection) : (),
    defined $host ? ('server.address' => $host, 'server.port' => 0+ $port)
    : (),
  );

  $self->add_breadcrumb({
    type     => 'query',
    category => 'query',
    message  => $description,
    data     => {%data},
  })
    if $self->breadcrumbs;

  my $parent = $self->tracing && Sentry::Scope->get_active_span or return;
  $spans->{ $event->{requestId} // '' } = $parent->start_child({
    origin      => $self->origin,
    op          => 'db',
    description => $description,
    data        => \%data,
  });
  return;
}

# The collection a command works on, if any; aggregate: 1 works on the
# database
sub _collection ($name, @command) {
  my $field = $COLLECTION_FIELD{$name} // return undef;
  my ($collection) = map { $_->[1] } grep { $_->[0] eq $field } @command;
  return
       defined $collection
    && !ref $collection
    && length $collection
    && $collection ne '1' ? $collection : undef;
}

# The command as JSON, in the order of its fields, which starts with the
# command's name. Without send_default_pii, values are "%s" as in
# sentry-python, but for names of collections and indexes and options;
# filters and documents keep their fields.
sub _json_command ($command) {
  my $shown
    = Sentry::Scope->get_client->get_options->{send_default_pii}
    ? sub ($field, $value) { _json($value) }
    : _value_shown(any { $_->[0] eq 'findAndModify' } $command->@*);

  my $json = '{'
    . join(',',
      map { encode_json("$_->[0]") . ':' . $shown->($_->[0], $_->[1]) }
      $command->@*) . '}';
  utf8::decode($json);
  return $json;
}

# How a field of a command is shown without send_default_pii. The field
# update of findAndModify is a document, else the collection.
sub _value_shown ($find_and_modify) {
  return sub ($field, $value) {
    return _json($value)
      if $SAFE_FIELDS{$field} || ($field eq 'update' && !$find_and_modify);
    return _json_masked($value) if $DOCUMENT_FIELDS{$field};
    return '[' . join(',', map { _json_masked($_) } _list($value)) . ']'
      if $field eq 'documents';
    return '[' . join(',', map { _json_stage($_) } _list($value)) . ']'
      if $field eq 'pipeline';
    return _MASKED;
  };
}

# A stage of an aggregation: the fields of $match are filters
sub _json_stage ($stage) {
  my @fields = _fields($stage);
  return _json($stage) if !any { $_->[0] eq '$match' } @fields;
  return '{' . join(
    ',',
    map {
      encode_json("$_->[0]") . ':'
        . ($_->[0] eq '$match' ? _json_masked($_->[1]) : _MASKED)
    } @fields
  ) . '}';
}

sub _json_masked ($document) {
  my @fields = _fields($document) or return _MASKED;
  return
    '{'
    . join(',', map { encode_json("$_->[0]") . ':' . _MASKED } @fields) . '}';
}

sub _json ($value) {
  no warnings 'recursion';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  if (my @fields = _fields($value)) {
    return
        '{'
      . join(',', map { encode_json("$_->[0]") . ':' . _json($_->[1]) } @fields)
      . '}';
  }
  return '[' . join(',', map { _json($_) } $value->@*) . ']'
    if ref $value eq 'ARRAY';
  return encode_json($value);
}

sub _list ($value) {
  return ref $value eq 'ARRAY' ? $value->@* : ($value);
}

# The fields of a document in their order, as [name, value]: the driver's
# are hashes tied to Tie::IxHash, BSON::Doc or Tie::IxHash objects, or plain
# hashes (sorted). Empty for anything else.
sub _fields ($document) {
  my $ref = ref $document;
  return () if !$ref;

  if (!blessed $document) {
    return () if $ref ne 'HASH';
    my @names = keys $document->%*;
    @names = sort @names if !tied $document->%*;
    return map { [$_, $document->{$_}] } @names;
  }
  if ($document->isa('BSON::Doc')) {
    my @pairs = $document->@*;
    return map { [@pairs[2 * $_, 2 * $_ + 1]] } 0 .. @pairs / 2 - 1;
  }
  return map { [$_, $document->FETCH($_)] } $document->Keys
    if $document->isa('Tie::IxHash');
  return ();
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MongoDB - Spans and breadcrumbs for MongoDB commands

=head1 DESCRIPTION

Enabled by default, active once the official driver L<MongoDB> is loaded.
Records every command sent to the server as span (op C<db>) and breadcrumb
(category C<query>), from the driver's command monitoring, like
sentry-python's PyMongo integration. Every L<MongoDB::MongoClient> gets a
C<monitoring_callback> for it, also those made before
L<Sentry::SDK/"init">; a callback the application passes is called as
well.

The description is the command as JSON. Without
L<Sentry::SDK/"send_default_pii">, values are replaced by C<%s>, as in
sentry-python: but for the names of collections and indexes and options
like C<limit>, C<ordered> and C<singleBatch>; filters (C<filter>, C<query>,
C<update>, C<$match> stages), and inserted C<documents> keep their field
names. Commands of the driver itself are not recorded: the handshake and
the heartbeats of server monitoring (C<hello>, C<isMaster>) and
authentication. Commands of user management, which the driver redacts,
are described by their name only. Spans and breadcrumbs carry the attributes sentry-python
sends: C<db.system.name> (C<mongodb>), C<db.driver.name> (C<MongoDB>),
C<db.namespace> (the database), C<db.operation.name> (the command),
C<db.collection.name> (if the command names one), C<db.query.text> (the
description), C<server.address> and C<server.port>. Failed commands get the
status C<internal_error>, the others C<ok>.

It relies on internals of the driver: C<BUILD> of
L<MongoDB::MongoClient> and the hash key its C<monitoring_callback> is
stored under.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.mongodb> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
