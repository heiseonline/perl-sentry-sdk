package Sentry::Tracing::NoopSpan;
use Sentry::Internal::Base 'Sentry::Tracing::Span';

use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Transport::ClientReports ();
use Sentry::Internal::DataCategory ();
use Sentry::Internal::SpanStatus ();

# https://develop.sentry.dev/sdk/telemetry/spans/#noop-span
# A span that is not recorded: its trace is not sampled (or tracing is
# disabled), or it matched ignore_spans. It has the interface of a span,
# records nothing and is never sent. Either it stands in for a recorded
# span (an ignored child: spans started in it are that span's children,
# outgoing requests carry that span), or it is the root of a span tree that
# is not recorded, or a span of such a tree.

Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'warn');

# The recorded span an ignored child stands in for
has 'parent';

# The discard reason of the client reports (sample_rate, ignored ...),
# recorded once it ends; undef while tracing is disabled
has 'reason';

# Of a root: whether its trace passes on a sampling decision (false if it
# was sampled out here), see to_trace_parent
has 'propagated_sampled';

has _ended => (is => 'rw', default => false);

# Of a root, $self->{_discarded}: the spans of its tree counted with it
# (see count_discarded). No attribute: a default costs every span made.

# Its ids are those of its trace: a root given none starts its own trace,
# rather than taking its trace from its ids as a recorded span does
has propagation_context => (
  is => 'lazy',
  default => sub ($self) {
    return undef if !$self->is_root_span;
    require Sentry::Internal::Tracing::PropagationContext;
    return Sentry::Internal::Tracing::PropagationContext->new;
  },
);

sub has_ended($self) {
  return $self->_ended;
}
sub ignore($self) {
  $self;
}
sub drop($self, @) {
  $self;
}

sub drop_reason($self) {
  my $parent = $self->parent;
  return $parent ? $parent->drop_reason : undef;
}

# The root of a unit of work that is not traced at all (e.g. an OPTIONS
# request, see Sentry::SDK/trace_options_requests), started and active in
# the scopes given: nothing in it is recorded or counted as discarded.
# Outgoing requests pass on the caller's decision, if any. %args: name,
# propagation_context, scopes (isolation and current). $core: of the client
# the unit of work runs under.
sub start_untraced($class, $core, %args) {
  my ($isolation, $current) = (delete $args{scopes})->@*;
  $core->before_start_root_span;
  return $class->new(%args)->start_in($isolation, $current, true);
}
# A span of the tree of $root that is not recorded
sub in_tree_of($class, $root) {
  return $class->new(_root => $root, reason => $root->reason);
}

sub sampled($self) {
  false;
}
sub is_recording($self) {
  false;
}

# The root of its tree: of the span an ignored child stands in for
sub root_span($self) {
  my $parent = $self->parent;
  return $parent ? $parent->root_span : $self->SUPER::root_span;
}

# Of the trace: the propagation context of the root, or the span an
# ignored child stands in for
sub _trace($self) {
  return $self->parent // $self->root_span->propagation_context;
}

sub trace_id($self, @) {
  return $self->_trace->trace_id;
}
sub span_id($self, @) {
  return $self->_trace->span_id;
}

sub get_name($self) {
  '';
}
sub get_status($self) {
  Sentry::Internal::SpanStatus::OK->value;
}
sub has_status($self) {
  false;
}
sub get_attributes($self) {
  {};
}
sub get_attribute($self, $) {
  undef;
}
sub get_links($self) {
  [];
}
sub name_source($self, @) {
  undef;
}
sub request($self, @) {
  undef;
}

sub set_name($self, @) {
  $self;
}
sub set_status($self, @) {
  $self;
}
sub set_http_status($self, @) {
  $self;
}
sub set_attribute($self, @) {
  $self;
}
sub set_attributes($self, @) {
  $self;
}
sub remove_attribute($self, @) {
  $self;
}
sub set_flag($self, @) {
  $self;
}
sub add_link($self, @) {
  $self;
}
sub add_links($self, @) {
  $self;
}

# Counted for the client reports, one per span: those of a tree with its
# root (see count_discarded). Fields read directly: every span ends.
sub end($self, @) {
  return if $self->_ended;
  $self->_ended(true);
  $self->release_scopes;
  my $reason = $self->reason // return;
  return if !$self->is_own;
  return $self->_record_discarded($reason, 1) if $self->{parent};
  return $self->count_discarded(1) if $self->{_root};
  return $self->_record_discarded($reason, 1 + ($self->{_discarded} // 0));
}

# $spans of the tree of this span, made or not (see
# Sentry::Instrumentation's recording_parent), count as discarded when its
# root ends: one record per tree, not one per span. A root that ended, or
# one of another process (a fork's copy), records them now; one never
# ended records none, as it is not counted itself. An ignored span has no
# tree of its own: it records them under its reason.
sub count_discarded($self, $spans) {
  return $self->_record_discarded($self->reason, $spans) if $self->{parent};
  my $root = $self->{_root} // $self;
  my $reason = $root->reason // return;
  return $root->_record_discarded($reason, $spans)
    if $root->_ended || !$root->is_own;
  $root->{_discarded} = ($root->{_discarded} // 0) + $spans;
  return;
}

sub _record_discarded($self, $reason, $spans) {
  Sentry::Internal::Client::Cores->of($self->client)->record_lost_event(
    $reason,
    Sentry::Internal::DataCategory::SPAN,
    $spans,
  );
  return;
}

# Events in it belong to the trace, not to a span that is never sent
sub get_trace_context($self) {
  return $self->_trace->get_trace_context;
}

# Outgoing requests carry the trace: the decision of a root sampled out
# here, else that of the trace, which the options of the client may make
sub to_trace_parent($self, $core = undef) {
  my $trace = $self->_trace;
  return $trace->to_trace_parent($core) if $self->parent;
  my $sampled = $self->root_span->propagated_sampled;
  return $trace->to_trace_parent(
    $core // Sentry::Internal::Client::Cores->of($self->client),
  ) if !defined $sampled;
  return join '-', $trace->trace_id, $trace->span_id, $sampled ? 1 : 0;
}

# A root ignored here leaves a context that says sampled (e.g. the
# incoming one) to nobody: callees would record spans whose parents never
# arrive. Others pass on what the head of the trace decided.
sub dynamic_sampling_context($self, $core) {
  return $self->parent->dynamic_sampling_context($core) if $self->parent;
  my $root = $self->root_span;
  my $propagation = $root->propagation_context;
  return $propagation->dynamic_sampling_context($core)
    if !defined $root->propagated_sampled;
  my %trace = (
    defined $root->sample_rate ? (sample_rate => $root->sample_rate) : (),
    sampled => 'false',
  );
  return ($root->reason // '') eq
    Sentry::Internal::Transport::ClientReports::IGNORED
    ? $propagation->not_sampled_dynamic_sampling_context($core, %trace)
    : $propagation->freeze_dynamic_sampling_context($core, %trace);
}

sub to_payload($self) {
  die "A span that is not recorded is never sent\n";
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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

=head2 count_discarded

  $span->count_discarded($spans);

C<$spans> spans of the tree of the span count as discarded with its
root, when that ends (at once if it has ended). A root that never ends
counts none of them, as it is not counted itself.

=head2 in_tree_of

  my $span = Sentry::Tracing::NoopSpan->in_tree_of($root);

A span of the tree of C<$root> that is not recorded, with its discard
reason.

=head2 start_untraced

  my $root = Sentry::Tracing::NoopSpan->start_untraced(
    $core,
    name => 'OPTIONS /',
    propagation_context => $propagation_context,
    scopes => [$isolation_scope, $current_scope],
  );

Starts the root of a unit of work that is not traced at all, active in
the scopes given: spans started in it are not recorded, nothing is
counted as discarded, and outgoing requests pass on the decision of the
caller, if any, else leave it to the services they call.

=cut
