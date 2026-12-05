package Sentry::Tracing::Span;
use Sentry::Base -base;

use Scalar::Util             qw(weaken);
use Sentry::Clock            ();
use Sentry::JSON             qw(false true);
use Sentry::Tracing::SpanId  ();
use Sentry::Tracing::Status  ();
use Sentry::Tracing::TraceId ();
use Sentry::Util             qw(without_empty);

# https://develop.sentry.dev/sdk/unified-api/tracing

# Created from span contexts of the application (start_child,
# start_transaction): see Sentry::Base
Sentry::Base::unknown_arguments(__PACKAGE__, 'warn');

# Like sentry-python: a span records the first flags evaluated in it
use constant MAX_FLAGS => 10;

has span_id => sub { Sentry::Tracing::SpanId->generate };

# Optional. A map or list of tags for this event. Each tag must be less than 200
# characters.
has tags => sub { {} };

# Required. Determines which trace the Span belongs to. The value should be 16
# random bytes encoded as a hex string (32 characters long).
has trace_id => sub { Sentry::Tracing::TraceId->generate };

# Recommended. Short code identifying the type of operation the span is
# measuring.
has op => undef;

# Optional. Longer description of the span's operation, which uniquely
# identifies the span but is consistent across instances of the span.
has description => undef;

# Required. A timestamp representing when the measuring started. The format is
# either a string as defined in RFC 3339 or a numeric (integer or float) value
# representing the number of seconds that have elapsed since the Unix epoch. The
# start_timestamp value must be greater or equal the timestamp value, otherwise
# the Span is discarded as invalid. Taken when the span is made, see new.
has start_timestamp => undef;

# When the span started by the monotonic clock, if it took its start
# itself: its end is the start plus the duration measured with it, as in
# sentry-python, so setting the system's time meanwhile cannot end it
# before it began
has _started_at => undef;

# Required. A timestamp representing when the measuring finished. The format is
# either a string as defined in RFC 3339 or a numeric (integer or float) value
# representing the number of seconds that have elapsed since the Unix epoch.
has timestamp => undef;

# Optional. Describes the status of the Span/Transaction.
has status => undef;

# Optional. Arbitrary data associated with this Span.
has data => undef;

# Feature flags evaluated in the span (see set_flag): flag => boolean
has _flags => sub { {} };

has parent_span_id => undef;

# What created the span: "manual" for the application, auto.<category>.<name>
# for integrations (e.g. auto.db.dbi), as the official SDKs send it
has origin => 'manual';

# Was this span chosen to be sent as part of the sample?
has sampled => undef;

has spans       => sub { [] };
has transaction => undef;

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  if (!defined $self->{start_timestamp}) {
    $self->{start_timestamp} = Sentry::Clock::now();
    $self->{_started_at}     = Sentry::Clock::monotonic();
  }
  return $self;
}

# A start the application sets is no longer the one the duration is
# measured from
sub start_timestamp ($self, @value) {
  return $self->{start_timestamp} if !@value;
  $self->{start_timestamp} = $value[0];
  delete $self->{_started_at};
  return $self;
}

sub start_child ($self, $span_context = {}) {
  my $child_span = Sentry::Tracing::Span->new({
    $span_context->%*,
    parent_span_id => $self->span_id,
    sampled        => $self->sampled,
    trace_id       => $self->trace_id,
  });

  # The transaction holds its spans; a strong reference back would be a cycle
  my $transaction = $self->transaction;
  $child_span->transaction($transaction);
  weaken $child_span->{transaction};

  # Beyond the limit the span is still usable, but not recorded
  push $self->spans->@*, $child_span
    if !$transaction || $transaction->_record_span;

  return $child_span;
}

# Ids as plain strings: events are data for before_send and JSON encoders
sub get_trace_context ($self) {
  return without_empty({
    data        => $self->_data,
    description => $self->description,
    op          => $self->op,
    origin      => $self->origin,
    status      => $self->status,
    tags        => $self->tags,
    $self->_ids,
  });
}

# The one of the trace, which its transaction holds
sub dynamic_sampling_context ($self, $client) {
  my $transaction = $self->transaction;
  return $transaction
    ? $transaction->dynamic_sampling_context($client)
    : $client->dynamic_sampling_context(trace_id => $self->trace_id);
}

sub TO_JSON ($self) {
  return without_empty({
    data            => $self->_data,
    description     => $self->description,
    op              => $self->op,
    origin          => $self->origin,
    start_timestamp => $self->start_timestamp,
    status          => $self->status,
    tags            => $self->tags,
    timestamp       => $self->timestamp,
    $self->_ids,
  });
}

sub _ids ($self) {
  return (
    parent_span_id => _string($self->parent_span_id),
    span_id        => _string($self->span_id),
    trace_id       => _string($self->trace_id),
  );
}

sub _string ($id) {
  return defined $id ? "$id" : undef;
}

sub to_trace_parent ($self) {
  my $sampled_string = '';

  if (defined $self->sampled) {
    $sampled_string = $self->sampled ? '-1' : '-0';
  }

  return $self->trace_id . '-' . $self->span_id . $sampled_string;
}

sub set_tag ($self, $key, $value) {
  $self->tags({ $self->tags->%*, $key => $value });
}

sub set_data ($self, $key, $value) {
  $self->data({ ($self->data // {})->%*, $key => $value });
}

# A flag evaluated again takes the new result, also in a full span, where
# sentry-python drops it: the span would show a result no longer true
sub set_flag ($self, $flag, $result) {
  my $flags = $self->_flags;
  my $key   = "flag.evaluation.$flag";
  $flags->{$key} = !!$result
    if exists $flags->{$key} || keys $flags->%* < MAX_FLAGS;
  return $self;
}

# Data set with set_data wins over a flag of the same key, as in
# sentry-python. Sentry reads db.system.name, which replaces db.system;
# older Relays (self-hosted Sentry) read only db.system, which the spans of
# transactions of sentry-python 2 and sentry-ruby still send.
sub _data ($self) {
  my $flags  = $self->_flags;
  my $data   = $self->data;
  my $system = $data && $data->{'db.system.name'};
  return $data
    if !$flags->%* && (!defined $system || exists $data->{'db.system'});
  return {
    (map { ($_ => $flags->{$_} ? true : false) } keys $flags->%*),
    defined $system ? ('db.system' => $system) : (),
    ($data // {})->%*,
  };
}

sub set_http_status ($self, $status) {
  $self->set_tag('http.status_code' => $status);
  $self->set_data('http.response.status_code' => 0+ $status);
  $self->status(Sentry::Tracing::Status->from_http_code($status));
}

# Finishing again would move the end and, for transactions, send them twice
sub finish ($self) {
  return if defined $self->timestamp;
  my $started_at = $self->_started_at;
  $self->timestamp(
    defined $started_at
    ? $self->start_timestamp + (Sentry::Clock::monotonic() - $started_at)
    : Sentry::Clock::now());
  return;
}

# Seconds since it started, by the monotonic clock if it can
sub elapsed ($self) {
  my $started_at = $self->_started_at;
  return
    defined $started_at
    ? Sentry::Clock::monotonic() - $started_at
    : Sentry::Clock::now() - $self->start_timestamp;
}

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::Span - A timed operation within a transaction

=head1 SYNOPSIS

  my $parent = Sentry::SDK->get_current_span or return;

  my $span = $parent->start_child({
    op          => 'file.read',
    description => 'read the price list',
  });
  $span->set_data('file.size' => -s $path);
  ...
  $span->finish;

=head1 DESCRIPTION

A span measures one operation (a database query, an HTTP request, a
template...) of a L<Sentry::Tracing::Transaction>, the root span. Spans are
sent with their transaction when it finishes; see
L<span operations|https://develop.sentry.dev/sdk/telemetry/traces/span-operations/>
for the usual values of C<op>.

The integrations create spans for the calls they instrument as children of
the active span (L<Sentry::SDK/"get_current_span">). Start a span of your
own with L</start_child>; a span is not made the active one by starting it
(see C<set_span> in L<Sentry::Scope>).

=head1 ATTRIBUTES

Accessors: they return the value; with an argument, they set it and return
the span.

=head2 op

Short code of the kind of operation, e.g. C<db.sql.query>.

=head2 description

What the span does, e.g. the SQL statement. Spans of the same kind of
operation should have the same description (no ids in it).

=head2 status

The outcome, one of the values of L<Sentry::Tracing::Status>, see
L</set_http_status>.

=head2 tags

A hash of tags; Sentry expects values of up to 200 characters.

=head2 data

A hash of further data, or C<undef>, see L</set_data>. Sent with
C<db.system> next to C<db.system.name> (unless set): Sentry reads the
latter, older versions (self-hosted Sentry) only the former, which
transactions of sentry-python 2 and sentry-ruby still carry.

=head2 start_timestamp, timestamp

Start and end as epoch seconds with fractions. C<timestamp> stays C<undef>
until the span has finished. The start is taken when the span is made,
unless given; the end is the start plus the duration by the monotonic
clock, so that setting the system's time meanwhile does not stretch,
shrink or reverse the span (as in sentry-python). With a start the
application gave or set, the end is the wall clock's time at
L</finish>.

=head2 trace_id, span_id, parent_span_id

The ids of the trace, of this span and of its parent: their hex values as
strings or as objects that stringify to them (see L<Sentry::Tracing::Id>).

=head2 sampled

Whether the trace is sampled, inherited from the parent. Unsampled spans
are never sent; sampled ones may still be dropped (see L</finish>).

=head1 CONSTANTS

=head2 MAX_FLAGS

10, the number of feature flags a span records (see L</set_flag>).

=head1 METHODS

=head2 start_child

  my $child = $span->start_child({ op => 'db.sql.query', description => $sql });

Starts a child span now with the given attributes; trace, parent and
sampling decision are taken from this span, whatever is given. Beyond C<max_spans> per transaction (see
L<Sentry::SDK/"max_spans">) the child works as usual, but is not sent.

=head2 set_tag

  $span->set_tag(cache_hit => 'true');

Sets a tag. Returns the span.

=head2 set_data

  $span->set_data('db.system.name' => 'mysql');

Sets an entry of L</data>. Returns the span.

=head2 set_flag

  $span->set_flag('new-checkout' => !!1);

Records the result of a feature flag evaluated in the span, sent as data
C<flag.evaluation.new-checkout> with a boolean value (Perl's truth of
C<$result>). Like sentry-python, a span records the first L</MAX_FLAGS>
flags; unlike there, a flag recorded already takes the new result even
then. Data set with
L</set_data> under the same key wins. L<Sentry::SDK/"add_feature_flag">
calls it for the active span. Returns the span.

=head2 set_http_status

  $span->set_http_status(404);

Sets the tag C<http.status_code>, the data C<http.response.status_code>
and the L</status> matching the code (see
L<Sentry::Tracing::Status/"from_http_code">). Returns the span.

=head2 finish

  $span->finish;

Ends the span now. Finishing it again changes nothing. Spans not finished
when their transaction finishes are not sent.

=head2 to_trace_parent

  my $sentry_trace = $span->to_trace_parent;    # "<trace_id>-<span_id>-1"

The value of the C<sentry-trace> header that makes this span the parent of
the receiving service's transaction. The sampling flag is left out if the
decision is unknown. L<Sentry::SDK/"get_traceparent, get_baggage">
gives the one of the current trace.

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 get_trace_context, dynamic_sampling_context, TO_JSON

The C<trace> context of events, the dynamic sampling context of the trace
and the span as sent to Sentry.

=head2 new, elapsed

The constructor (spans are started with L</start_child> or
L<Sentry::SDK/"start_transaction">), and the seconds since the span
started, by the monotonic clock unless its start was given.

=head2 spans, transaction

The child spans and the transaction the span belongs to (weakly
referenced).

=head1 SEE ALSO

L<Sentry::Tracing::Transaction>, L<Sentry::SDK/"get_current_span">,
L<Sentry::SDK/"start_transaction">

=cut
