package Sentry::Integration::MongoDB;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation      qw(guarded);
use Sentry::Internal::SpanStatus ();

use List::Util                               qw(any);
use Scalar::Util                             qw(blessed);
use Sentry::Internal::DataScrubber::Filtered qw(FILTERED);
use Sentry::Instrumentation::Patcher         ();
use Sentry::Internal::CallContext            ();
use Sentry::Internal::Phases                 ();
use Sentry::Internal::JSON                   qw(encode_json);
use Sentry::Internal::Normalizer             ();
use Sentry::Internal::Text                   qw(truncate);

# Spans for the commands of the official driver, from its command
# monitoring events

sub origin ($self) {'auto.db.mongodb'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::Db'}

# Command fields shown also parameterized: names of collections and
# indexes, options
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

# Stages whose argument is a number of documents, no value of the data
my %SAFE_STAGES = map { ($_ => 1) } qw($limit $skip);

use constant {
  _MASKED      => '"?"',
  _FILTERED    => encode_json(FILTERED),
  _MORE        => encode_json(Sentry::Internal::Normalizer::CUT),
  _MORE_FIELDS => encode_json('...') . ':'
    . encode_json(Sentry::Internal::Normalizer::CUT),
  _MAX_DEPTH   => 10,
  _MAX_BREADTH => 100,
  _MAX_VALUES  => 1000,
};

sub install ($self) {
  my $class = ref $self;

  # The callback is a constructor argument: every client gets one, also
  # those made before init, so not by patch, which needs a client; whether
  # to record is decided per command. BUILD runs for clients of subclasses
  # as well.
  Sentry::Instrumentation::Patcher::when_loaded(
    'MongoDB::MongoClient' => sub {
      return if $self->is_disabled;
      my $problem = Sentry::Integration::Base::missing_api(
        ['MongoDB::MongoClient', qw(BUILD monitoring_callback)]);
      return $self->disable($problem) if defined $problem;

      my $phases = Sentry::Internal::Phases->new(
        $class,
        "$class MongoDB::MongoClient::BUILD",
        {
          before => sub ($integration, $context, $client, @) {
            $client->{monitoring_callback}
              = _monitor($class, $client->{monitoring_callback});
            return;
          },
        }
      );
      Sentry::Instrumentation::Patcher::around('MongoDB::MongoClient',
        'BUILD', $phases->wrapper($self), $class);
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
    guarded(sub {
      # A client destroyed at exit reports its topology closing: the SDK's
      # state may be gone by then, and there is nothing left to record
      return if $class->is_disabled || ${^GLOBAL_PHASE} eq 'DESTRUCT';
      my $context     = Sentry::Internal::CallContext->current;
      my $integration = $context->integration($class) or return;
      $integration->_on_event($integration->instrumentation($context),
        \%spans, $event);
    });
    return $callback ? $callback->($event) : ();
  };
}

sub _on_event ($self, $db, $spans, $event) {
  my $type = $event->{type} // '';
  if ($type eq 'command_started') {
    $self->_started($db, $spans, $event);
  } elsif ($type eq 'command_succeeded' || $type eq 'command_failed') {
    my $span = delete $spans->{ $event->{requestId} // '' } or return;
    $span->set_status(
      Sentry::Internal::SpanStatus->from_failed($type eq 'command_failed'));
    $db->add_query_source($span);
    $span->end;
  }
  return;
}

sub _started ($self, $db, $spans, $event) {
  my $name = $event->{commandName} // '';
  return if $DRIVER_COMMANDS{ lc $name };

  my @command
    = grep { !$PROTOCOL_FIELDS{ $_->[0] } } _fields($event->{command});
  my $collection = _collection($name, @command);
  my ($host, $port)
    = ($event->{connectionId} // '') =~ /\A\[?(.*?)\]?:([0-9]+)\z/;

  my %data = $db->span_data(
    system     => 'mongodb',
    driver     => 'MongoDB',
    operation  => $name,
    namespace  => $event->{databaseName},
    collection => $collection,
    address    => $host,
    port       => $port,
  )->%*;

  # The driver redacts commands of user management to an empty one
  my ($parameterized, $text, $text_parameterized, %text);
  if (@command) {
    $parameterized = _json_command($db, \@command, 0);
    ($text, $text_parameterized)
      = $db->query_text($parameterized,
        sub { _json_command($db, \@command, 1) });
    %text = ('db.query.text' => $text);
  }
  my %as_is       = $text_parameterized ? %text : ();
  my %scrubbed    = (%data, $text_parameterized ? () : %text);
  my $description = $db->span_name(\%data, $parameterized);

  $db->add_breadcrumb({
    type          => 'query',
    category      => 'query',
    message       => $text // $description,
    data          => {%scrubbed},
    parameterized =>
      { $text_parameterized ? (message => $text) : (), data => {%as_is}, },
  })
    if $self->breadcrumbs;

  my $parent = $db->parent_span or return;
  $spans->{ $event->{requestId} // '' } = $db->start_child_span(
    $parent,
    {
      op            => 'db',
      description   => $description,
      data          => \%scrubbed,
      parameterized => \%as_is,
    }
  );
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
# command's name. Parameterized (without $with_values), values are "?" as
# https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/ asks,
# but for names of collections and indexes and options; filters, documents
# and the stages of pipelines keep their fields; it is not scrubbed
# (https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization-in-the-sdk).
# With values, credentials in the data are filtered, as everywhere in the
# SDK; the command's syntax (its fields, the safe ones' values, e.g. an
# index's key) holds none. Commands may carry huge documents (bulk
# inserts): like event data, what is shown is limited in depth, breadth,
# length and number of values.
sub _json_command ($db, $command, $with_values) {
  my $context = {
    scrubber         => $with_values ? $db->scrubber : undef,
    max_value_length => $db->context->options->max_value_length,
    values_left      => _MAX_VALUES,
  };
  my $shown = $with_values
    ? sub ($field, $value) {
      return $SAFE_FIELDS{$field}
      ? _json_syntax($context, $value)
      : _json($context, $value, _MAX_DEPTH);
    }
    : _value_shown($context, any { $_->[0] eq 'findAndModify' } $command->@*);

  my $json = '{'
    . join(',',
    map { encode_json("$_->[0]") . ':' . $shown->($_->@*) } $command->@*)
    . '}';
  utf8::decode($json);
  return $json;
}

# "name":value of a field [name, value], with $shown->(name, value)
sub _member ($context, $field, $shown) {
  my ($name, $value) = $field->@*;
  return
    encode_json("$name") . ':'
    . ($context->{scrubber} && $context->{scrubber}->is_sensitive($name)
      ? _FILTERED
      : $shown->($name, $value));
}

# How a field of a command is shown parameterized. The field
# update of findAndModify is a document, else the collection.
sub _value_shown ($context, $find_and_modify) {
  return sub ($field, $value) {
    return _json_syntax($context, $value)
      if $SAFE_FIELDS{$field} || ($field eq 'update' && !$find_and_modify);
    return _json_masked($context, $value) if $DOCUMENT_FIELDS{$field};
    return _json_list($context, $value, \&_json_masked)
      if $field eq 'documents';
    return _json_list($context, $value, \&_json_stage)
      if $field eq 'pipeline';
    return _MASKED;
  };
}

# A value of the command's syntax, not scrubbed
sub _json_syntax ($context, $value) {
  local $context->{scrubber} = undef;    ## no critic (Variables::ProhibitLocalVars)
  return _json($context, $value, _MAX_DEPTH);
}

sub _json_list ($context, $value, $json_of) {
  return '['
    . _members($context, [_list($value)],
      sub ($v) { $json_of->($context, $v) }, _MORE) . ']';
}

# A stage of an aggregation, e.g. {"$match":{"name":"?"}}: the arguments
# of all stages may hold values ($geoNear's places, $search's terms), but
# those of $limit and $skip
sub _json_stage ($context, $stage) {
  my @fields = _fields($stage) or return _MASKED;
  my $shown  = sub ($name, $value) {
    return $SAFE_STAGES{$name}
      ? _json($context, $value, _MAX_DEPTH)
      : _json_masked($context, $value);
  };
  return '{'
    . _members($context, \@fields, sub ($f) { _member($context, $f, $shown) },
      _MORE_FIELDS) . '}';
}

sub _json_masked ($context, $document) {
  my @fields = _fields($document) or return _MASKED;
  return '{' . _members(
    $context,
    \@fields,
    sub ($field) {
      _member($context, $field, sub (@) {_MASKED});
    },
    _MORE_FIELDS
  ) . '}';
}

sub _json ($context, $value, $depth) {
  no warnings 'recursion';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  if (my @fields = _fields($value)) {
    return '"[Object]"' if $depth <= 0;
    my $shown = sub ($name, $field) { _json($context, $field, $depth - 1) };
    return '{'
      . _members($context, \@fields,
        sub ($f) { _member($context, $f, $shown) }, _MORE_FIELDS) . '}';
  }
  if (ref $value eq 'ARRAY') {
    return '"[Array]"' if $depth <= 0;
    return '['
      . _members($context, $value,
        sub ($v) { _json($context, $v, $depth - 1) }, _MORE) . ']';
  }
  return encode_json(truncate($value, $context->{max_value_length}));
}

# The JSON of the first members, each by $json_of, followed by $more if
# breadth or values ran out
sub _members ($context, $members, $json_of, $more) {
  my @shown;
  for my $member ($members->@*) {
    if (@shown >= _MAX_BREADTH || $context->{values_left} <= 0) {
      push @shown, $more;
      last;
    }
    $context->{values_left}--;
    push @shown, $json_of->($member);
  }
  return join ',', @shown;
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

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MongoDB - Spans and breadcrumbs for MongoDB commands

=head1 DESCRIPTION

Enabled by default, active once the official driver L<MongoDB> is loaded.
Records every command sent to the server as span (op C<db>) and breadcrumb
(category C<query>), from the driver's command monitoring. Every L<MongoDB::MongoClient> gets a
C<monitoring_callback> for it, also those made before
L<Sentry::SDK/"init">; a callback the application passes is called as
well.

The span is named after the command as JSON, parameterized as
L<https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/>
asks: values are C<"?">, but for the names of collections and indexes and
options like C<limit>, C<ordered> and C<singleBatch>; filters (C<filter>,
C<query>, C<update>), inserted C<documents> and the arguments of the
stages of pipelines keep their field names (C<$limit> and C<$skip> their
number). The span name never holds values, as server-side scrubbing does
not read it. The attribute C<db.query.text> and the breadcrumb are the
same JSON, with L<Sentry::SDK/"send_default_pii"> with the values. Fields
named like credentials (e.g. C<password>, C<api_key>, see
L<Sentry::SDK/"send_default_pii">) in documents, filters and pipelines are
C<[Filtered]> also then; the command's own fields and safe values (e.g.
the C<key> of an index) are not. Big commands (e.g. bulk inserts) are
shown in part: at most 10 levels deep, 100 fields or elements per document
or list and 1000 in all, with values cut at
L<Sentry::SDK/"max_value_length">. Commands of the driver itself are not
recorded: the handshake and the heartbeats of server monitoring
(C<hello>, C<isMaster>) and authentication. Commands of user management,
which the driver redacts, are named after the command and the database
(e.g. C<createUser admin>). Spans and breadcrumbs carry the attributes
C<db.system.name> (C<mongodb>), C<db.driver.name> (C<MongoDB>),
C<db.namespace> (the database), C<db.operation.name> (the command),
C<db.collection.name> (if the command names one), C<db.query.text>,
C<server.address> and C<server.port>. Failed commands get the status
C<error>, the others C<ok>.

It relies on internals of the driver: C<BUILD> of
L<MongoDB::MongoClient> and the hash key its C<monitoring_callback> is
stored under.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.mongodb> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
