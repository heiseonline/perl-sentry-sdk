package Sentry::Tracing::Span;
use Sentry::Internal::Base -base;

use Carp ();
use Scalar::Util qw(blessed weaken);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Clock ();
use Sentry::Internal::DataCategory ();
use Sentry::FeatureFlags ();
use Sentry::Internal::Id::Span ();
use Sentry::Internal::Id::Trace ();
use Sentry::Internal::JSON qw(json_false json_true);
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Process ();
use Sentry::Internal::SpanStatus ();
use Sentry::Internal::TransactionSource ();
use Sentry::Internal::Transport::ClientReports ();
use Sentry::Internal::Value qw(described);

# https://develop.sentry.dev/sdk/telemetry/spans/
# A span that is recorded and sent to Sentry once it ends, on its own (span
# streaming). Started by Sentry::Scope->start_span; spans that are not
# recorded are Sentry::Tracing::NoopSpans with the same interface.

Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'warn');

# A span records the first flags evaluated in it
# Spec: foundations/client/integrations/feature-flags/#tracking-feature-flag-evaluations
use constant MAX_FLAGS => 10;

has name => (default => '');
has trace_id => (is => 'lazy', default => sub {
  Sentry::Internal::Id::Trace->generate;
});
has span_id => (is => 'lazy', default => sub {
  Sentry::Internal::Id::Span->generate;
});
has 'parent_span_id';
has 'start_timestamp'; # taken when made, see new
has 'end_timestamp';

# When the span started by the monotonic clock, if it took its start
# itself: its end is the start plus the duration measured with it, so
# setting the system's time meanwhile cannot end it before it began
has '_started_at';

# ok or error; undef while not set, which is sent as ok
has _status => (is => 'rw');
has _attributes => (is => 'lazy', default => sub { {} });
has _links => (is => 'lazy', default => sub { [] });
has _flag_count => (is => 'rw', default => 0);

# The root span of the span tree within this service (the segment of the
# protocol); undef for the root itself. Held strongly, a child may end
# after its root: the root holds nothing of its descendants.
has '_root';

# The process that started it (see Sentry::Internal::Process->id), the only one to
# send it: a forked child holds copies of its parent's spans
has '_owner';

# The fork of the current scope it is active in (see start_in), the span
# active before and the scopes in effect before, restored when it ends; the
# scopes it started in, whose data it is sent with even if it ends in a
# callback running in others. Released when it ends. Its fork holds it, so
# a child holds the fork weakly: a child never ended must not keep the
# scopes of a request alive. A root span keeps them, as a request may end
# after its handler returned; its integration ends it.
has [qw(
  _active_in _previous_span _previous_context _isolation_scope _current_scope
)] => (is => 'rw');

# Of the root span only: how its name was made (see set_name), its trace
# (whose dynamic sampling context it freezes), its sampling decision and
# request data the application set
has 'name_source';
has propagation_context => (
  default => sub ($self) {
    return undef if !$self->is_root_span;
    require Sentry::Internal::Tracing::PropagationContext;
    return Sentry::Internal::Tracing::PropagationContext->new(
      trace_id => $self->trace_id,
    );
  },
);
has 'sample_rate';
has 'sampling_method';
has request => (is => 'rw');
# Why its spans are not sent, as client report reason, once it was
# dropped after it started (see drop)
has _drop_reason => (is => 'rw');

# What a span dropped alone (see drop) would leave without its parent: its
# recorded children not dropped, and its ids once handed out (events,
# logs, outgoing requests, also those of ignored children standing in
# for it). The parent, held weakly, counts its children.
has _kept_children => (is => 'rw', default => 0);
has _referenced => (is => 'rw', default => false);
has '_parent';

sub new($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->{_owner} //= Sentry::Internal::Process->id;
  $self->{name} = "$self->{name}" if defined $self->{name};
  $self->{start_timestamp} = _epoch(start => $self->{start_timestamp})
    if defined $self->{start_timestamp};
  if (!defined $self->{start_timestamp}) {
    $self->{start_timestamp} = Sentry::Internal::Clock::now();
    $self->{_started_at} = Sentry::Internal::Clock::monotonic();
  }

  # Made now: in the order spans start, and before a fork
  $self->$_ for qw(trace_id span_id);
  return $self;
}

# A start set later is no longer the one the duration is measured from
sub start_timestamp($self, @value) {
  return $self->{start_timestamp} if !@value;
  $self->{start_timestamp} = _epoch(start => $value[0]) // return $self;
  delete $self->{_started_at};
  return $self;
}

sub end_timestamp($self, @value) {
  return $self->{end_timestamp} if !@value;
  $self->{end_timestamp} = _epoch(end => $value[0]) // return $self;
  return $self;
}

# Epoch seconds as number: the SDK computes with them, and JSON would send
# numbers as text as such, which Relay rejects
sub _epoch($which, $timestamp) {
  my $epoch = Sentry::Internal::Clock::epoch_of($timestamp);
  logger->warn(
    "Ignoring the $which of the span " .
      described($timestamp) .
      ': neither epoch seconds nor a date and time object',
  ) if !defined $epoch;
  return $epoch;
}

# The start plus the duration by the monotonic clock if it can
sub _now($self) {
  my $started_at = $self->_started_at;
  return defined $started_at
    ? $self->start_timestamp +
      (Sentry::Internal::Clock::monotonic() - $started_at)
    : Sentry::Internal::Clock::now();
}

# Seconds since it started, by the monotonic clock if it can
sub elapsed($self) {
  my $started_at = $self->_started_at;
  return defined $started_at
    ? Sentry::Internal::Clock::monotonic() - $started_at
    : Sentry::Internal::Clock::now() - $self->start_timestamp;
}

sub took_longer_than($self, $milliseconds) {
  return Sentry::Internal::Clock::milliseconds($self->elapsed) > $milliseconds;
}

# Recorded spans are sampled; see Sentry::Tracing::NoopSpan for the others
sub sampled($self) {
  true;
}
sub is_recording($self) {
  true;
}

sub root_span($self) {
  return $self->_root // $self;
}

sub has_ended($self) {
  return defined $self->end_timestamp;
}

# Whether this process sends it: the one that started it. A forked child
# has copies of its parent's spans, which the parent sends; spans the child
# starts in them are its own.
sub is_own($self) {
  return Sentry::Internal::Process->owns($self->_owner);
}

sub is_root_span($self) {
  return !$self->_root;
}

# A root recording nothing that began before the SDK had a client (a
# request, see Sentry::Instrumentation::Web::Request) joins the trace its
# scopes continue once init made one
sub join_trace($self, $propagation_context) {
  Carp::croak('Only a root span that records nothing joins another trace')
    if !$self->is_root_span || $self->is_recording;
  $self->{propagation_context} = $propagation_context;
  return $self;
}

# A recorded child of this span, started now
sub new_child($self, $name) {
  $self->{_kept_children}++;
  my $child = __PACKAGE__->new(
    trace_id => $self->trace_id,
    parent_span_id => $self->span_id,
    _root => $self->root_span,
    name => $name,
  );
  weaken($child->{_parent} = $self);
  return $child;
}

# Whether dropping it alone would leave something referring to it
sub has_dependents($self) {
  return $self->_kept_children > 0 || $self->_referenced;
}

# The spec ignores spans only when they start (ignore_spans), but the spans
# of a root span wait in the buffer until it ends: a decision taken later,
# e.g. after the dispatch of a request, can still drop them. Outgoing
# requests in it pass on a negative decision then (see to_trace_parent).
sub ignore($self) {
  if (!$self->is_root_span) {
    logger->warn('Only root spans can be ignored once started');
    return $self;
  }
  return $self->drop(Sentry::Internal::Transport::ClientReports::IGNORED);
}

# The client of the call that started it: it sends the span or counts it
# as discarded, also if the span ends after the application changed
# clients. Not weakly: a weak reference per span costs more than the
# span's own bookkeeping, and spans end. Once that client is closed (e.g.
# by init again during a request), or if it was none (without DSN, before
# init), the client in effect: a request spanning init ends with the
# client init made.
sub started_by($self, $client) {
  $self->{_client} = $client;
  return $self;
}

sub client($self) {
  my $client = $self->{_client};
  return $client if $client && $client->is_active;
  return Sentry::Internal::Client::Cores->current_client;
}

# Of a root span: it and its children are not sent, which the client
# reports count under $reason. Before it ends, while they wait in the
# buffer. Of another span: it alone, if nothing refers to it.
sub drop($self, $reason) {
  return $self if $self->is_ignored || $self->has_ended;
  if (!$self->is_root_span) {
    return $self if $self->has_dependents;
    $self->_drop_reason($reason);
    my $parent = $self->_parent;
    $parent->_kept_children($parent->_kept_children - 1) if $parent;
    return $self;
  }
  $self->_drop_reason($reason);

  # A forked child drops what it buffered: the spans it started in it
  Sentry::Internal::Client::Cores->of($self->client)->drop_buffered_spans_of(
    $self,
  );
  return $self;
}

# Whether it or its root span was dropped once started
sub is_ignored($self) {
  return defined $self->drop_reason;
}

# Read directly: asked for every span that ends. A root has no root.
sub drop_reason($self) {
  my $root = $self->{_root};
  return $self->{_drop_reason} // ($root && $root->{_drop_reason});
}

sub get_name($self) {
  return $self->name;
}

# A root span is renamed by the application unless a source says otherwise
sub set_name($self, $name, $source = undef) {
  $self->{name} = "$name";
  return $self->_set_name_source(
    $source // Sentry::Internal::TransactionSource::CUSTOM,
  );
}

# Read-only to others: the name source goes with the name, and only a
# root span has one. undef: none set, sent as custom.
sub _set_name_source($self, $source) {
  return $self if !$self->is_root_span;
  $self->{name_source} = defined $source
    ? Sentry::Internal::TransactionSource->of($source)->value
    : undef;
  return $self;
}

sub get_status($self) {
  return $self->_status // Sentry::Internal::SpanStatus::OK->value;
}

# A string of the application's, or one of Sentry::Internal::SpanStatus
sub set_status($self, $status) {
  my $known = Sentry::Internal::SpanStatus->parse($status);
  return $self->_status($known->value) if $known;
  logger->warn(
    "Ignoring the span status '@{[ $status // 'undef' ]}': ok or error",
  );
  return $self;
}

# Whether the status was set, e.g. by an integration before the SDK sets
# the one of how the call ended
sub has_status($self) {
  return defined $self->_status;
}

sub set_http_status($self, $status) {
  $self->set_attribute('http.response.status_code' => 0 + $status);
  return $self->set_status(Sentry::Internal::SpanStatus->from_http($status));
}

# The source of the name of a root span is its name_source
sub get_attributes($self) {
  return {
    $self->_attributes->%*,
    $self->is_root_span
      ? (
        Sentry::Internal::TransactionSource::ATTRIBUTE() =>
          $self->name_source //
          Sentry::Internal::TransactionSource::CUSTOM->value,
      )
      : (),
  };
}

sub get_attribute($self, $key) {
  return $self->get_attributes->{$key};
}

# undef removes it: empty attributes are not sent
sub set_attribute($self, $key, $value) {
  return $self->remove_attribute($key) if !defined $value;

  # The spec allows it on root spans only
  return $self->_set_name_source($value)
    if $key eq Sentry::Internal::TransactionSource::ATTRIBUTE;
  $self->_attributes->{$key} = $value;
  return $self;
}

sub set_attributes($self, $attributes) {
  $self->set_attribute($_ => $attributes->{$_}) for keys $attributes->%*;
  return $self;
}

sub remove_attribute($self, $key) {
  return $self->_set_name_source(undef)
    if $key eq Sentry::Internal::TransactionSource::ATTRIBUTE;
  delete $self->_attributes->{$key};
  return $self;
}

# A flag evaluated again takes the new result, also in a full span: the
# span would show a result no longer true otherwise
sub set_flag($self, $flag, $result) {
  $result = Sentry::FeatureFlags->checked($flag, $result) // return $self;
  my $key = "flag.evaluation.$flag";
  my $attributes = $self->_attributes;
  return $self
    if !exists $attributes->{$key} && $self->_flag_count >= MAX_FLAGS;
  $self->_flag_count($self->_flag_count + 1) if !exists $attributes->{$key};
  $attributes->{$key} = $result ? json_true : json_false;
  return $self;
}

# A span (or one of its kind) or { trace_id, span_id, sampled, attributes }
sub add_link($self, $link) {
  push $self->_links->@*, _link($link);
  return $self;
}

sub add_links($self, $links) {
  $self->add_link($_) for $links->@*;
  return $self;
}

sub get_links($self) {
  return [map { +{ %$_ } } $self->_links->@*];
}

sub _link($link) {
  return {
    trace_id => "@{[ $link->trace_id ]}",
    span_id => "@{[ $link->span_id ]}",
    sampled => $link->sampled ? json_true : json_false,
  } if blessed $link && $link->can('span_id');
  my %link = ref $link eq 'HASH' ? $link->%* : ();
  # Objects that stringify to hex (ids of other libraries) count as hex
  my ($trace_id, $span_id) =
    map { defined $_ ? "$_" : undef } @link{qw(trace_id span_id)};
  $trace_id = Sentry::Internal::Id::Trace->parse($trace_id);
  $span_id = Sentry::Internal::Id::Span->parse($span_id);
  if (!$trace_id || !$span_id) {
    my $given =
      ref $link eq 'HASH'
        ? join ', ',
          map { "$_ @{[ $link{$_} // 'undef' ]}" } qw(trace_id span_id)
        : $link // 'undef';
    logger->log("Ignored a link without valid ids: $given", __PACKAGE__);
    return;
  }
  @link{qw(trace_id span_id)} = ("$trace_id", "$span_id");
  $link{sampled} = $link{sampled} ? json_true : json_false
    if exists $link{sampled};
  return \%link;
}

# Ending again changes nothing. The span is sent now, with the data of the
# scopes it started in.
sub end($self, $end_timestamp = undef) {
  return if defined $self->end_timestamp;
  $self->end_timestamp($end_timestamp) if defined $end_timestamp;
  $self->end_timestamp($self->_now) if !defined $self->end_timestamp;

  # Held here: the fork of a child may go once it is no longer in effect
  my ($isolation, $current) = $self->release_scopes;
  return if !$self->is_own;

  # Dropped, it is only counted: the data of its scopes would go nowhere,
  # and merging them costs most of what a span does that is dropped as
  # quick (e.g. an included template)
  if (my $reason = $self->drop_reason) {
    Sentry::Internal::Client::Cores->of($self->client)->record_lost_event(
      $reason,
      Sentry::Internal::DataCategory::SPAN,
      1,
    );
    return;
  }

  require Sentry::Scope;
  return Sentry::Scope->get_current_scope->capture_span($self)
    if !$isolation || !$current;
  Sentry::Scope->use_scopes($isolation, $current, sub {
    $current->capture_span($self);
  });
  return;
}

# Of an ending span: it lets go of the scopes it started in and is no
# longer active. Returns the scopes it is sent with.
sub release_scopes($self) {
  my $isolation = $self->_isolation_scope;
  my $current = $self->is_root_span
    ? $self->_current_scope
    : $self->_active_in // $self->_current_scope;
  $self->_isolation_scope(undef)->_current_scope(undef);
  $self->_deactivate;
  return ($isolation, $current);
}

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/#current-scope:
# an active span forks the current scope in effect and is the span of the
# fork, which is in effect in its place until the span ends: spans started
# then are its children, and what is set on the current scope meanwhile is
# the span's. Callbacks bound meanwhile keep the fork. A scope not in
# effect is not forked: nothing would put the fork in effect. Remembers the
# scopes it is sent with.
sub start_in($self, $isolation, $current, $active) {
  $self->_isolation_scope($isolation)->_current_scope($current);
  return $self if !$active;

  require Sentry::Scope::Context;
  my $previous = Sentry::Scope::Context->active;
  return $self if $previous->current != $current;

  my $fork = $current->clone->set_span($self);
  $self->_previous_span($current->span)->_previous_context(
    $previous,
  )->_active_in($fork);
  Sentry::Scope::Context->replace(
    Sentry::Scope::Context->new(
      isolation => $previous->isolation,
      current => $fork,
    ),
  );
  weaken $self->{_active_in};

  # A child never ended must not keep the scopes of a request: its fork
  # holds it, and it holds the fork and the scope it forked weakly. Data
  # set in a fork no longer in effect at its end (e.g. of a callback that
  # returned) is lost, the scope it forked is sent with then.
  if ($self->is_root_span) {
    $self->_current_scope($fork);
  } else {
    weaken $self->{_current_scope};
  }
  return $self;
}

# The scopes in effect before it started are again, unless another span or
# a block put others in effect meanwhile; those of spans before it that
# have ended are skipped (spans ending out of order). Callbacks still
# running in its fork get the span active before. The scopes before are
# kept only while a span started in its fork may still restore them: a
# span kept after its end must not keep them.
sub _deactivate($self) {
  my $fork = $self->_active_in or return;
  $self->_active_in(undef);
  my ($previous, $context) = ($self->_previous_span, $self->_previous_context);
  while ($previous && $previous->has_ended) {
    $context = $previous->_previous_context // $context;
    $previous = $previous->_previous_span;
  }
  $fork->set_span($previous) if ($fork->span // 0) == $self;

  my $active = Sentry::Scope::Context->active;
  if ($context && $active->current == $fork) {
    Sentry::Scope::Context->replace($context);
  } elsif (_waits_for($active->current->span, $self)) {
    return;
  }
  $self->_previous_span(undef)->_previous_context(undef);
  return;
}

# Whether $span is a span started after $self in its fork, which restores
# what $self would have
sub _waits_for($span, $self) {
  while ($span && $span != $self) {
    $span = $span->_previous_span;
  }
  return !!$span;
}

# The trace context of events. Ids as plain strings: events are data for
# before_send and JSON encoders.
sub get_trace_context($self) {
  $self->_referenced(true);
  my $attributes = $self->_attributes;
  return {
    trace_id => "@{[ $self->trace_id ]}",
    span_id => "@{[ $self->span_id ]}",
    defined $self->parent_span_id
      ? (parent_span_id => "@{[ $self->parent_span_id ]}")
      : (),
    map {
      defined $attributes->{"sentry.$_"}
        ? ($_ => $attributes->{"sentry.$_"})
        : ()
    } qw(op origin),
  };
}

# Negative once it or its root span was dropped: callees would record
# spans whose parents are never sent. Requests sent before cannot be
# recalled.
sub to_trace_parent($self, $core = undef) {
  $self->_referenced(true);
  return join '-', $self->trace_id, $self->span_id, $self->is_ignored ? 0 : 1;
}

# The one of the trace, made from the root span if it is the head of the
# trace, frozen once made. Names made from URLs are left out: they may carry
# ids and are no good for sampling rules. Not sampled once the root span
# was dropped, as to_trace_parent says.
sub dynamic_sampling_context($self, $core) {
  my $root = $self->root_span;
  my $name = $root->name;
  my $propagation = $root->propagation_context;
  my %trace = (
    defined $root->sample_rate
      ? (sample_rate => $root->sample_rate, sampled => 'true')
      : (),
    ($root->name_source // '') ne
      Sentry::Internal::TransactionSource::URL->value && length $name
      ? (transaction => $name)
      : (),
  );
  return $root->is_ignored
    ? $propagation->not_sampled_dynamic_sampling_context($core, %trace)
    : $propagation->freeze_dynamic_sampling_context($core, %trace);
}

# The span as sent (span v2), attributes as plain values
sub to_payload($self) {
  my $links = $self->_links;
  return {
    trace_id => "@{[ $self->trace_id ]}",
    span_id => "@{[ $self->span_id ]}",
    defined $self->parent_span_id
      ? (parent_span_id => "@{[ $self->parent_span_id ]}")
      : (),
    name => length $self->name ? $self->name : '<unlabeled span>',
    status => $self->get_status,
    is_segment => $self->is_root_span ? json_true : json_false,
    start_timestamp => $self->start_timestamp,
    end_timestamp => $self->end_timestamp,
    attributes => $self->get_attributes,
    $links->@* ? (links => $self->get_links) : (),
  };
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::Span - A timed operation, sent to Sentry when it ends

=head1 SYNOPSIS

  my $span = Sentry::SDK->start_span({
    name       => 'read the price list',
    attributes => { 'sentry.op' => 'file.read' },
  });
  $span->set_attribute('file.size' => -s $path);
  ...
  $span->end;

=head1 DESCRIPTION

A span measures one operation: a request, a job, a database query, an
HTTP request, a template... Spans form a tree; the span without parent in
this service (the root span, e.g. the one of a request) groups the others
under its name, e.g. C<GET /users/:id>. Each span is sent on its own once
it ends (span streaming, see
L<the spec|https://develop.sentry.dev/sdk/telemetry/spans/>).

Spans are started with L<Sentry::SDK/"start_span">. Spans that are not
recorded (their trace is not sampled, or they match
L<Sentry::SDK/"ignore_spans">) are L<Sentry::Tracing::NoopSpan>s, which
have the same methods and do nothing.

=head1 METHODS

=head2 end

  $span->end;
  $span->end($epoch_seconds);
  $span->end($datetime);

Ends the span now or at the given time, and sends it. The time is seconds
since the epoch (also as text) or an object of L<DateTime>, L<Time::Piece>,
L<Time::Moment> or another class with an C<epoch> method; anything else is
ignored with a warning: the span ends now. If it is the active
span, the span active before becomes active again. Ending it again
changes nothing.

=head2 get_name, set_name

  $span->set_name('GET /users/:id');
  $root->set_name('GET /users/:id', 'route');

The name: a low-cardinality description of what the span does. A root
span takes the source of the name as well, see L</name_source>.

=head2 get_attributes, get_attribute, set_attribute, set_attributes, remove_attribute

  $span->set_attribute('db.system.name' => 'mysql');
  $span->set_attributes({ 'cache.hit' => !!1, 'cache.key' => [$key] });

Attributes, see L<Sentry conventions|https://conventions.sentry.dev/>:
strings, numbers, booleans and lists of one of them. Setting C<undef>
removes one. C<sentry.op> is the kind of operation (e.g. C<db>,
C<http.client>, see
L<span operations|https://develop.sentry.dev/sdk/telemetry/traces/span-operations/>),
C<sentry.origin> what started the span (C<manual> unless an integration
did). C<get_attributes> returns a copy.

=head2 get_status, set_status, has_status

  $span->set_status('error');

C<ok> (the default) or C<error>. C<has_status> tells whether one was set.

=head2 set_http_status

  $span->set_http_status(404);

Sets the attribute C<http.response.status_code> and the status: C<error>
for codes from 400 on.

=head2 set_flag

  $span->set_flag('new-checkout' => !!1);

Records the result of a feature flag evaluated in the span as attribute
C<flag.evaluation.new-checkout>. A span records the first L</MAX_FLAGS>
flags; a flag recorded already takes the new result even then.
L<Sentry::SDK/"add_feature_flag"> calls it for the active span. Results that
are no boolean are ignored with a warning (see
L<Sentry::FeatureFlags/checked>).

=head2 add_link, add_links, get_links

  $span->add_link($span_of_the_previous_job);
  $span->add_link({
    trace_id => $trace_id,
    span_id => $span_id,
    attributes => { 'sentry.link.type' => 'previous_trace' },
  });

Links to other spans, e.g. of other traces. A link given as hash needs a
valid C<trace_id> and C<span_id> (hex, in any case); others are left out,
with a debug message.

=head2 trace_id, span_id, parent_span_id

The ids of the trace, of the span and of its parent: hex strings or
objects that stringify to them (see C<Sentry::Internal::Id>).

=head2 start_timestamp, end_timestamp

Epoch seconds with fractions; C<end_timestamp> is C<undef> until the span
has ended. The start is taken when the span starts; the end is the start
plus the duration by the monotonic clock, so that setting the system's
time meanwhile does not stretch, shrink or reverse the span. Both take
times as L</end> does; they ignore anything else with a warning.

=head2 name_source

  my $root = Sentry::SDK->start_span({
    name => 'import',
    parent_span => undef,
  });
  say $root->name_source; # custom

Of a span started without parent: how its name was made, see
L<sources|https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/transaction/#transaction-annotations>:
C<custom> (the default), C<url>, C<route>, C<view>, C<component> or
C<task>. Names from URLs (C<url>) may be grouped by Sentry and are kept out
of the dynamic sampling context. See L<Sentry::SDK/"set_transaction_name">.

=head2 ignore, is_ignored

  my $root = Sentry::SDK->start_span({ name => 'import' });
  ...;
  $root->ignore if !$changes;
  $root->end;

Of a span started without parent: ignores it with all its children after
it started, as L<Sentry::SDK/"ignore_current_request"> does for the unit of
work running now, including that outgoing requests pass on a negative
sampling decision until it ends; on other spans it warns and does
nothing. C<is_ignored> tells whether the span or its root span was
ignored or dropped.

=head2 drop, drop_reason

  $root->drop('event_processor');

Internal. Of a root span that has not ended: drops it with its children
like L<ignore|/"ignore, is_ignored">, which the client reports count under the reason given
(e.g. for L<Sentry::SDK/trace_ignore_status_codes>). Of another span that
has not ended: drops it alone, unless something refers to it (see
L</"new_child, has_dependents">). C<drop_reason> is that reason, of the
span or its root span.

=head2 sampled, is_recording, has_ended

True for recorded spans (false for L<Sentry::Tracing::NoopSpan>s), and
whether the span has ended.

=head1 CONSTANTS

=head2 MAX_FLAGS

10, the number of feature flags a span records (see L</set_flag>).

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 new

Spans are started with L<Sentry::SDK/"start_span">.

=head2 started_by, client

  $span->started_by($client);
  my $client = $span->client;

The client of the call that started the span, which sends it (see
C<Sentry::Internal::Tracing::SpanStart>); the client in effect for a span
started otherwise.

=head2 new_child, has_dependents

  my $child = $span->new_child($name);

A recorded child of the span, started now; spans are started with
L<Sentry::SDK/"start_span">. C<has_dependents> tells whether something
refers to the span: a recorded child not dropped, or its ids handed out
(C<get_trace_context>, C<to_trace_parent>) for events, logs or
outgoing requests.

=head2 elapsed

The seconds since the span started, by the monotonic clock.

=head2 took_longer_than

  $span->took_longer_than(100);

Whether more milliseconds than given passed since the span started.

=head2 root_span, is_root_span

The span started without parent in this service (the segment of the
protocol) whose tree the span belongs to: the span of the request or job,
the span itself if it has no parent here; and whether the span is that
one.

=head2 is_own

Whether this process sends the span: the one that started it, not a
forked child, which has copies of its parent's spans.

=head2 get_trace_context, to_trace_parent, dynamic_sampling_context

  my $sentry_trace = $span->to_trace_parent;
  my $context = $span->dynamic_sampling_context($core);

The C<trace> context of events, the C<sentry-trace> header and the
dynamic sampling context of the trace. C<$core> is the C<Sentry::Internal::Client::Core> of the client
in effect; C<to_trace_parent> takes it as well, optionally: its options decide what
a span that is not recorded passes on (see L<Sentry::Tracing::NoopSpan>).

=head2 to_payload

The span as sent, with attributes as plain values.

=head2 start_in, release_scopes

  $span->start_in($isolation_scope, $current_scope, $active);
  my ($isolation_scope, $current_scope) = $span->release_scopes;

Of L<Sentry::Internal::Tracing::SpanStart> and of a span ending: the
scopes the span starts in and is sent with; an active span is the span of
a fork of the current scope, in effect in its place until it ends.
C<release_scopes> lets go of them and returns them.

=head2 propagation_context, sample_rate, sampling_method, request

Of a root span: its trace, its sampling decision, and request data set by
the application, sent instead of the one of the request served.

=head2 join_trace

  $root->join_trace($isolation_scope->propagation_context);

Of a root span that records nothing and began before the SDK had a
client: puts it in the trace its scopes continue once
L<Sentry::SDK/"init"> made one. Dies for other spans.

=head1 SEE ALSO

L<Sentry::SDK/"start_span">, L<Sentry::Tracing::NoopSpan>

=cut
