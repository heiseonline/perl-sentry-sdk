package Sentry::Internal::Event;
use Sentry::Internal::Base -base;

use Scalar::Util             qw(blessed);
use Sentry::Envelope         ();
use Sentry::Envelope::Item   ();
use Sentry::Internal::Logger ();
use Sentry::Internal::Text   qw(truncate);
use Sentry::Internal::Value  qw(without_empty);

# An event on its way through the client (see
# Sentry::Internal::Client::EventPipeline): its fields as the protocol defines them
# (https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/),
# checked and normalized once when it is made of data, so that the steps
# rely on their shape. Hooks and processors get it as plain data
# (to_hash) and return such data, which becomes an event again (through).
# Subclasses: Sentry::Internal::Event::Error (errors and messages) and
# Sentry::Internal::Event::Feedback.

# How a field is checked when an event is made of data: anything (scalar),
# a hash, a list (a single value becomes one), or a list of hashes that may
# come wrapped in { values => [...] } (values, breadcrumbs). Those not
# listed are kept as given, for the protocol has more fields than the SDK
# acts on.
use constant {
  SCALAR_FIELD      => 'scalar',
  HASH_FIELD        => 'hash',
  LIST_FIELD        => 'list',
  VALUES_FIELD      => 'values',
  BREADCRUMBS_FIELD => 'breadcrumbs',
};

sub fields ($class) {
  return (
    event_id    => SCALAR_FIELD,
    timestamp   => SCALAR_FIELD,
    platform    => SCALAR_FIELD,
    level       => SCALAR_FIELD,
    logger      => SCALAR_FIELD,
    transaction => SCALAR_FIELD,
    server_name => SCALAR_FIELD,
    release     => SCALAR_FIELD,
    dist        => SCALAR_FIELD,
    environment => SCALAR_FIELD,
    sdk         => HASH_FIELD,
    modules     => HASH_FIELD,
    user        => HASH_FIELD,
    request     => HASH_FIELD,
    contexts    => HASH_FIELD,
    tags        => HASH_FIELD,
    extra       => HASH_FIELD,
    fingerprint => LIST_FIELD,
    breadcrumbs => BREADCRUMBS_FIELD,
  );
}

# Read-only: update sets them, checked as from_hash checks them
has [keys %{ { __PACKAGE__->fields } }] => (is => 'ro');

# The fields the SDK does not act on, as given
has _other => (is => 'lazy', default => sub { {} });

# Fields the class implies, e.g. the type of feedback: set when the event
# becomes data, not taken from data
sub implied_fields ($class) { return () }

# The type of its envelope item
sub item_type ($self) { die ref($self) . " has no item type\n" }

# An event of the data of capture_event, a processor or a hook: feedback
# for type feedback, else an error or message. Called on a subclass, an
# event of that class. A copy: the data may be the caller's. Dies if it is
# no hash; fields of the wrong shape are left out with a warning.
sub from_hash ($class, $data) {
  die "it is no hash\n" if ref $data ne 'HASH';
  $class
    = ($data->{type} // '') eq 'feedback'
    ? 'Sentry::Internal::Event::Feedback'
    : 'Sentry::Internal::Event::Error'
    if $class eq __PACKAGE__;

  my $kinds   = _kinds($class);
  my %implied = $class->implied_fields;
  my (%fields, %other);
  for my $name (keys $data->%*) {
    next if exists $implied{$name};
    my $kind = $kinds->{$name};
    if (!$kind) {
      $other{$name} = $data->{$name};
      next;
    }
    my $value = _checked($kind, $name, $data->{$name});
    $fields{$name} = $value if defined $value;
  }
  return $class->new(%fields, _other => \%other);
}

sub _checked ($kind, $name, $value) {
  return undef  if !defined $value;
  return $value if $kind eq SCALAR_FIELD;
  return $value if $kind eq HASH_FIELD && ref $value eq 'HASH';
  if ($kind eq LIST_FIELD) {
    return $value   if ref $value eq 'ARRAY';
    return [$value] if !ref $value;
  }
  if ($kind eq VALUES_FIELD || $kind eq BREADCRUMBS_FIELD) {
    my $values = ref $value eq 'HASH'
      && exists $value->{values} ? $value->{values} : $value;
    if (ref $values eq 'ARRAY') {
      my @hashes = grep { ref eq 'HASH' } $values->@*;
      Sentry::Internal::Logger::logger()
        ->warn("Leaving out the values of $name that are no hashes")
        if @hashes < $values->@*;
      return \@hashes;
    }
  }
  my $expected = $kind eq HASH_FIELD ? 'hash' : 'list';
  Sentry::Internal::Logger::logger()
    ->warn("Leaving out the event field $name, which is no $expected");
  return undef;
}

# The event as plain data, as hooks and processors get it: exceptions and
# threads in { values => [...] } with their stack traces as sent, the
# breadcrumbs a list. A copy, which they may change.
sub to_hash ($self) {
  my $kinds = _kinds(ref $self);
  my %data  = ($self->_other->%*, $self->implied_fields);
  for my $name (keys $kinds->%*) {
    my $value = $self->{$name} // next;
    my $kind  = $kinds->{$name};
    $data{$name}
      = $kind eq VALUES_FIELD
      ? { values => [map { _with_serialized_stacktrace($_) } $value->@*] }
      : $kind eq BREADCRUMBS_FIELD ? [$value->@*]
      :                              $value;
  }
  return \%data;
}

sub _with_serialized_stacktrace ($value) {
  my $stacktrace = $value->{stacktrace};
  return { $value->%* }
    if !(blessed $stacktrace
      && $stacktrace->isa('Sentry::Internal::Stacktrace'));
  return { $value->%*, stacktrace => $stacktrace->to_payload };
}

# Passes the event as plain data to $code (a hook, the processors, the
# scope), which returns data or undef to drop it. Returns the event of that
# data, of this class whatever its type says, or undef.
sub through ($self, $code) {
  my $data = $code->($self->to_hash) // return undef;
  return ref($self)->from_hash($data);
}

# The fields of a class by name: asked several times for every event
{
  my %Kinds;

  sub _kinds ($class) {
    return $Kinds{$class} //= { $class->fields };
  }
}

# Sets fields of the class, dying on others: a misspelt name would be
# lost. Values of the wrong shape are left out with a warning.
sub update ($self, %fields) {
  my $kinds = _kinds(ref $self);
  for my $name (keys %fields) {
    my $kind = $kinds->{$name} // die ref($self) . " has no field $name\n";
    $self->{$name} = _checked($kind, $name, $fields{$name});
  }
  return $self;
}

# Sets the fields that have no value yet, to those of %defaults with one
sub fill ($self, %defaults) {
  return $self->update(map { ($_ => $defaults{$_}) }
    grep { !defined $self->$_ && defined $defaults{$_} } keys %defaults);
}

# Contexts of the event win over those given
sub fill_contexts ($self, %contexts) {
  return $self->update(contexts => { %contexts, ($self->contexts // {})->%* });
}

# https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/contexts/#trace-context
sub trace_context ($self) {
  my $trace = ($self->contexts // {})->{trace};
  return ref $trace eq 'HASH' ? $trace : undef;
}

# The id of the trace the event is linked by, undef if it is linked by none
sub trace_id ($self) {
  my $trace_id = ($self->trace_context // {})->{trace_id};
  return defined $trace_id && !ref $trace_id ? "$trace_id" : undef;
}

# The parts filled with arbitrary data by the application or integrations
# must not break serialization or bloat the event, e.g. SQL statements of
# breadcrumbs or header values (see Sentry::Internal::Normalizer)
sub normalize ($self, $normalizer) {
  $self->update(map { ($_ => $normalizer->normalize($self->$_)) }
    grep { defined $self->$_ } qw(contexts extra request user));

  # Each item on its own: the depth limit is meant for the data inside
  my $breadcrumbs = $self->breadcrumbs;
  $self->update(
    breadcrumbs => [map { $normalizer->normalize($_) } $breadcrumbs->@*])
    if $breadcrumbs;
  return $self;
}

# The envelope of the event, its item first, then those that come with it
# (attachments). $sampling_context: the dynamic sampling context of the
# event's trace, if the SDK has one (see Sentry::Internal::Scope::Trace).
sub to_envelope ($self, $dsn, $sampling_context = undef, @items) {
  my $envelope
    = Sentry::Envelope->for_items($dsn, $self->sdk, $self->to_envelope_item,
      @items);
  my $headers = $envelope->headers;
  $headers->{event_id} = $self->event_id;
  my $trace = $self->_dynamic_sampling_context($dsn, $sampling_context);
  $headers->{trace} = $trace if $trace;
  return $envelope;
}

# https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/
# The one given, which is frozen; else what the event tells of its trace
sub _dynamic_sampling_context ($self, $dsn, $sampling_context) {
  my $trace_id = $self->trace_id // return undef;
  return $sampling_context if $sampling_context;

  my %context = (
    trace_id    => $trace_id,
    public_key  => $dsn && $dsn->user,
    release     => $self->release,
    environment => $self->environment,
  );
  return { map { defined $context{$_} ? ($_ => $context{$_}) : () }
      keys %context };
}

sub to_envelope_item ($self) {
  return Sentry::Envelope::Item->new(
    type    => $self->item_type,
    payload => $self->to_payload
  );
}

use constant _MAX_TAG_VALUE_LENGTH => 200;

# The event as sent: without fields lacking a value. Breadcrumbs wrapped
# as the spec recommends
# (https://develop.sentry.dev/sdk/foundations/state-management/scopes/breadcrumbs/#event-payload).
# Tag values are strings of at most 200 characters (longer ones Sentry
# drops): JSON encoders would send numbers as numbers and references to
# scalars as booleans.
sub to_payload ($self) {
  my $payload     = $self->to_hash;
  my $breadcrumbs = delete $payload->{breadcrumbs};
  $payload->{breadcrumbs} = { values => $breadcrumbs }
    if $breadcrumbs && $breadcrumbs->@*;

  my $tags = $payload->{tags};
  $payload->{tags}
    = { map { ($_ => _tag_value($tags->{$_})) }
    grep { defined $tags->{$_} } keys $tags->%* }
    if $tags;
  return without_empty($payload);
}

sub _tag_value ($value) {
  return $$value ? 'true' : 'false'
    if ref $value eq 'SCALAR'
    || (blessed $value && $value->isa('JSON::PP::Boolean'));

  return truncate("$value", _MAX_TAG_VALUE_LENGTH);
}

# Subclasses, which inherit what is defined above
require Sentry::Internal::Event::Error;
require Sentry::Internal::Event::Feedback;

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Event - Internal: an event on its way through the client

=head1 SYNOPSIS

  my $event = Sentry::Internal::Event->from_hash(\%event);    # error or feedback
  $event = $event->through(sub ($data) { $hook->($data, $hint) }) // ...;
  my $envelope = $event->to_envelope($dsn, \%sampling_context, @attachments);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
event of L<Sentry::Internal::Client::EventPipeline>: its fields, checked and
normalized when it is made of data (C<from_hash>), and what the steps do
with them. Hooks and processors keep getting plain data: C<to_hash> is
the event as they see it, C<through($code)> passes it to them and makes
an event of what they return. Its fields are read-only but for
C<update(%fields)>, which checks them as C<from_hash> does and dies on a
name that is no field. C<to_envelope> and C<to_envelope_item> are
the event as sent: the dynamic sampling context given is the C<trace>
header if it is of the trace the event is linked by.
L<Sentry::Internal::Event::Error> holds errors and messages,
L<Sentry::Internal::Event::Feedback> feedback.

=cut
