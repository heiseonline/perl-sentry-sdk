package Sentry::Internal::Client::Buffer::Spans;
use Sentry::Internal::Base 'Sentry::Internal::Client::Buffer';

use Sentry::Internal::Clock             ();
use Sentry::Envelope::Item              ();
use Sentry::Internal::Tracing::SpanSize qw(estimated_bytes fitted);

# https://develop.sentry.dev/sdk/telemetry/spans/#span-buffer
# Spans waiting to be sent, by trace: an envelope carries the spans of one
# trace, as its header is the trace's dynamic sampling context. A trace is
# sent once its root span has ended (as a request ends), once it holds
# 1000 spans or about 1 MB; all are sent once the oldest span has waited
# the interval (the option batch_flush_interval; checked when spans come
# and by send_due: Perl has no flusher thread), by flush and at exit. At the end of a request nothing more: the
# request's trace went with its root span. An envelope holds at most 1000
# spans and about 1 MB, each span cut to fit (see
# Sentry::Internal::Tracing::SpanSize): Relay rejects all spans of an item
# beyond its size limit, 1 MiB by the spec
# (https://develop.sentry.dev/sdk/foundations/envelopes/#size-limits), as
# the batch processor's
# (https://develop.sentry.dev/sdk/foundations/processing/batch-processor/).

use constant {
  MAX_SPANS => Sentry::Envelope::Item::MAX_SPANS,
  MAX_BYTES => Sentry::Internal::Tracing::SpanSize::MAX_BYTES,
};

has sends_at_request_end => !!0;

# Required. Called with a root span at sending: the dynamic sampling
# context of its trace, frozen as late as possible
has sampling_context_of => undef;

# trace id => { spans => [{ payload, root, segment_name, bytes }], bytes }
has _traces => sub { {} };

# Of traces that are due, in the order they became due
has _due => sub { [] };

# Without the dynamic sampling context, which the spec requires in the
# envelope header, the spans would be sent wrong: no buffer then
sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  die "Sentry::Internal::Client::Buffer::Spans needs sampling_context_of\n"
    if ref $self->sampling_context_of ne 'CODE';
  return $self;
}

# $item: payload (the span as sent), root (its root span) and segment_name
# (the root's name when the span was captured)
sub add ($self, $item, $now = Sentry::Internal::Clock::monotonic()) {
  my $due      = $self->SUPER::add($item, $now);
  my $trace_id = $item->{payload}{trace_id};
  my $trace    = $self->_traces->{$trace_id};
  push $self->_due->@*, $trace_id
    if $trace->{spans}->@* >= MAX_SPANS
    || $trace->{bytes} >= MAX_BYTES
    || $item->{payload}{is_segment};
  return $due || !!$self->_due->@*;
}

sub keep ($self, $item) {
  my $trace = $self->_traces->{ $item->{payload}{trace_id} }
    //= { spans => [], bytes => 0 };
  ($item->{payload}, $item->{bytes}) = fitted($item->{payload});
  push $trace->{spans}->@*, $item;
  $trace->{bytes} += $item->{bytes};
  return;
}

# Of a root span ignored late (see Sentry::Tracing::Span/ignore): its
# spans waiting here. Returns how many were dropped.
sub drop_spans_of ($self, $root) {
  $self->forget_parent;
  my $traces   = $self->_traces;
  my $trace_id = "@{[ $root->trace_id ]}";
  my $trace    = $traces->{$trace_id} or return 0;
  my @kept     = grep { $_->{root} != $root } $trace->{spans}->@*;
  my $dropped  = $trace->{spans}->@* - @kept;
  if (@kept) {
    $trace->{spans} = \@kept;
    $trace->{bytes} = 0;
    $trace->{bytes} += $_->{bytes} for @kept;
  } else {
    delete $traces->{$trace_id};
  }
  $self->set_item_count($self->_spans_left);
  return $dropped;
}

sub forget ($self) {
  $self->_traces({})->_due([]);
  return;
}

# The traces that are due, or all if the oldest span has waited long
# enough or $all
sub take_batches ($self, %args) {
  $self->forget_parent;
  my $traces = $self->_traces;
  return ()                                     if !$traces->%*;
  return $self->_batches(sort keys $traces->%*) if $args{all} || $self->is_due;

  my %seen;
  my @due = grep { $traces->{$_} && !$seen{$_}++ } $self->_due->@*;
  $self->_due([]);
  return $self->_batches(@due);
}

sub _batches ($self, @trace_ids) {
  my $traces = $self->_traces;
  my @batches;
  for my $trace_id (@trace_ids) {
    my $spans = delete($traces->{$trace_id})->{spans};
    my $root  = $spans->[0]{root};
    my $trace = $self->sampling_context_of->($root);
    my @named = map { _named($_) } $spans->@*;
    for my $chunk (_chunks(\@named)) {
      my @payloads = map { $_->{payload} } $chunk->@*;
      push @batches,
        {
          trace => $trace,
          items => [Sentry::Envelope::Item->for_spans(\@payloads)]
        };
    }
  }
  $self->set_item_count($self->_spans_left);
  $self->_due([grep { $traces->{$_} } $self->_due->@*]);
  return @batches;
}

sub _spans_left ($self) {
  my $left = 0;
  $left += $_->{spans}->@* for values $self->_traces->%*;
  return $left;
}

# Of at most MAX_SPANS spans and MAX_BYTES
sub _chunks ($spans) {
  my @chunks;
  my $bytes = 0;
  for my $span ($spans->@*) {
    if (!@chunks
      || $chunks[-1]->@* >= MAX_SPANS
      || $bytes + $span->{bytes} > MAX_BYTES) {
      push @chunks, [];
      $bytes = 0;
    }
    push $chunks[-1]->@*, $span;
    $bytes += $span->{bytes};
  }
  return @chunks;
}

# The span with the current segment name, sized again if it changed
sub _named ($item) {
  my $payload = _with_current_segment_name($item);
  return $item if $payload == $item->{payload};
  return { payload => $payload, bytes => estimated_bytes($payload) };
}

# Spans end before their root is named after its route: the name it has
# now, unless before_send_span chose another.
sub _with_current_segment_name ($item) {
  my $payload   = $item->{payload};
  my $attribute = $payload->{attributes}{'sentry.segment.name'};
  my $root      = $item->{root};
  return $payload
    if !$attribute
    || !$root
    || $attribute->{value} ne $item->{segment_name}
    || $root->get_name eq $item->{segment_name}
    || !length $root->get_name;
  return {
    $payload->%*,
    attributes => {
      $payload->{attributes}->%*,
      'sentry.segment.name' => { %$attribute, value => $root->get_name },
    },
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Buffer::Spans - Internal: spans waiting to be sent

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Internal::Client::Buffer> of spans by trace (see
L<the span buffer|https://develop.sentry.dev/sdk/telemetry/spans/#span-buffer>):
C<take_batches> returns the traces due, each as items of at most 1000 spans
and about 1 MB with the trace's dynamic sampling context for the envelope
header.

=cut
