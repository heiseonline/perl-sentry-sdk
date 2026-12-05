package Sentry::Tracing::NoopSpan;
use Sentry::Base 'Sentry::Tracing::Span';

use Sentry::Process ();

# https://develop.sentry.dev/sdk/telemetry/spans/#noop-span
# A span that is not recorded: its trace is not sampled (or tracing is
# disabled), or it matched ignore_spans. It has the interface of a span,
# records nothing and is never sent. Either it stands in for a recorded
# span (an ignored child: spans started in it are that span's children,
# outgoing requests carry that span), or it is the root of a span tree that
# is not recorded, or a span of such a tree.

Sentry::Base::unknown_arguments(__PACKAGE__, 'warn');

# The recorded span an ignored child stands in for
has parent => undef;

# The discard reason of the client reports (sample_rate, ignored ...),
# recorded once it ends; undef while tracing is disabled
has reason => undef;

# Of a root: whether its trace passes on a sampling decision (false if it
# was sampled out here), see to_trace_parent
has propagated_sampled => undef;

has _ended => !!0;

sub has_ended    ($self) { return $self->_ended }
sub sampled      ($self) { !!0 }
sub is_recording ($self) { !!0 }

# The root of its tree: of the span an ignored child stands in for
sub root_span ($self) {
  my $parent = $self->parent;
  return $parent ? $parent->root_span : $self->SUPER::root_span;
}

sub is_own ($self) {
  my $parent = $self->parent;
  return Sentry::Process->owns($self->_owner)
    && ( $parent ? $parent->is_own : $self->is_root_span
      || $self->root_span->is_own);
}

# Of the trace: the propagation context of the root, or the span an
# ignored child stands in for
sub _trace ($self) {
  return $self->parent // $self->root_span->propagation_context;
}

sub trace_id ($self, @) { return $self->_trace->trace_id }
sub span_id  ($self, @) { return $self->_trace->span_id }

sub get_name       ($self)    {''}
sub get_status     ($self)    {'ok'}
sub has_status     ($self)    { !!0 }
sub get_attributes ($self)    { {} }
sub get_attribute  ($self, $) {undef}
sub get_links      ($self)    { [] }
sub name_source    ($self, @) {undef}
sub request        ($self, @) {undef}

sub set_name         ($self, @) {$self}
sub set_status       ($self, @) {$self}
sub set_http_status  ($self, @) {$self}
sub set_attribute    ($self, @) {$self}
sub set_attributes   ($self, @) {$self}
sub remove_attribute ($self, @) {$self}
sub set_flag         ($self, @) {$self}
sub add_link         ($self, @) {$self}
sub add_links        ($self, @) {$self}

# Counted for the client reports, one per span
sub end ($self, @) {
  return if $self->_ended;
  $self->_ended(!!1);
  $self->_deactivate;
  $self->_isolation_scope(undef)->_current_scope(undef);
  my $reason = $self->reason // return;
  return if !$self->is_own;

  require Sentry::Scope;
  Sentry::Scope->get_client->record_lost_event($reason, span => 1);
  return;
}

# Events in it belong to the trace, not to a span that is never sent
sub get_trace_context ($self) { return $self->_trace->get_trace_context }

# Outgoing requests carry the trace: the decision of a root sampled out
# here, else that of the trace
sub to_trace_parent ($self) {
  my $trace = $self->_trace;
  return $trace->to_trace_parent if $self->parent;
  my $sampled = $self->root_span->propagated_sampled;
  return $trace->to_trace_parent if !defined $sampled;
  return join '-', $trace->trace_id, $trace->span_id, $sampled ? 1 : 0;
}

sub dynamic_sampling_context ($self, $client) {
  return $self->parent->dynamic_sampling_context($client) if $self->parent;
  my $root = $self->root_span;
  return $root->propagation_context->freeze_dynamic_sampling_context(
    $client,
    defined $root->sample_rate
    ? (sample_rate => $root->sample_rate, sampled => 'false')
    : (),
  ) if defined $root->propagated_sampled;
  return $root->propagation_context->dynamic_sampling_context($client);
}

sub to_payload ($self) { die "A span that is not recorded is never sent\n" }

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::NoopSpan - A span that is not recorded

=head1 SYNOPSIS

  my $span = Sentry::SDK->start_span({ name => 'health check' });
  $span->set_attribute(...);    # does nothing if $span is not recorded
  $span->end;

=head1 DESCRIPTION

What L<Sentry::SDK/"start_span"> returns for a span that is not recorded:
its trace is not sampled (or tracing is disabled), or it matches
L<Sentry::SDK/"ignore_spans">. It has the methods of
L<Sentry::Tracing::Span>; they change nothing, getters return empty values
(C<''>, C<{}>, C<ok>), L<Sentry::Tracing::Span/"is_recording"> and
L<Sentry::Tracing::Span/"sampled"> are false. It is never sent; ending it
counts it as discarded for the client reports.

Spans started in a span that was ignored become children of its parent;
spans started in a span tree that is not recorded are not recorded either.

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 parent, reason, propagated_sampled

The recorded span an ignored span stands in for, the discard reason of
the client reports, and whether the trace of a root passes on a negative
sampling decision.

=cut
