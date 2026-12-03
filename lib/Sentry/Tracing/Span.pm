package Sentry::Tracing::Span;
use Sentry::Base -base;

use Scalar::Util             qw(weaken);
use Sentry::Tracing::SpanId  ();
use Sentry::Tracing::Status  ();
use Sentry::Tracing::TraceId ();
use Sentry::Util             qw(without_empty);
use Time::HiRes              qw(time);

# https://develop.sentry.dev/sdk/unified-api/tracing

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
# the Span is discarded as invalid.
has start_timestamp => sub {time};

# Required. A timestamp representing when the measuring finished. The format is
# either a string as defined in RFC 3339 or a numeric (integer or float) value
# representing the number of seconds that have elapsed since the Unix epoch.
has timestamp => undef;

# Optional. Describes the status of the Span/Transaction.
has status => undef;

# Optional. Arbitrary data associated with this Span.
has data => undef;

has parent_span_id => undef;

# Was this span chosen to be sent as part of the sample?
has sampled => undef;

has spans       => sub { [] };
has transaction => undef;
has request     => undef;

sub start_child ($self, $span_context = {}) {
  my $child_span = Sentry::Tracing::Span->new({
    $span_context->%*,
    parent_span_id  => $self->span_id,
    sampled         => $self->sampled,
    trace_id        => $self->trace_id,
    start_timestamp => time,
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
    data        => $self->data,
    description => $self->description,
    op          => $self->op,
    status      => $self->status,
    tags        => $self->tags,
    $self->_ids, $self->_sampling_context,
  });
}

# The sampling decision of the trace, which belongs into the dynamic
# sampling context of the envelope. Carried in the trace context like in
# sentry-python; the client takes it out before sending.
sub _sampling_context ($self) {
  my $transaction = $self->transaction or return ();
  my $sample_rate = $transaction->sample_rate // return ();
  return (
    dynamic_sampling_context => {
      sample_rate => "$sample_rate",
      sampled     => $transaction->sampled ? 'true' : 'false',
    }
  );
}

sub TO_JSON ($self) {
  return without_empty({
    data            => $self->data,
    description     => $self->description,
    op              => $self->op,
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

sub set_http_status ($self, $status) {
  $self->set_tag('http.status_code' => $status);
  $self->data({
    ($self->data // {})->%*, 'http.response.status_code' => 0+ $status });
  $self->status(Sentry::Tracing::Status->from_http_code($status));
}

# Finishing again would move the end and, for transactions, send them twice
sub finish ($self) {
  return if defined $self->timestamp;
  $self->timestamp(time);
  return;
}

1;
