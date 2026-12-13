package Sentry::Internal::Scope::TraceState;
use Sentry::Internal::Base -base;

use Sentry::Internal::Process                     ();
use Sentry::Internal::Tracing::PropagationContext ();

# https://develop.sentry.dev/sdk/foundations/trace-propagation/

# The trace of a scope's unit of work (e.g. a request), see
# Sentry::Internal::Tracing::PropagationContext: made when first read.
# Integrations set a new one where a unit of work begins. A new trace
# makes a new state, so that clones, which every request makes, share the
# state instead of copying it.
has _context => (is => 'ro');

# Of the process's isolation scope (outside of units of work): the process
# the trace belongs to (see Sentry::Internal::Process->id). A forked child
# (e.g. a prefork worker) is a unit of work of its own: outside of
# requests, its events must not join the trace of its parent and
# siblings. A trace the parent continued (e.g. from SENTRY_TRACE) goes on
# in the child. Clones have none: theirs is a trace of their own.
has owner => (is => 'ro');

# The one of the process's isolation scope
sub of_process ($class) {
  return $class->new(owner => Sentry::Internal::Process->id);
}

sub propagation_context ($self) {
  my $context = $self->{_context};
  my $owner   = $self->{owner};
  if (defined $owner && !Sentry::Internal::Process->owns($owner)) {
    $self->{owner} = Sentry::Internal::Process->id;
    undef $context if $context && !$context->is_continued;
  }
  return $self->{_context} = $context
    // Sentry::Internal::Tracing::PropagationContext->new;
}

# Blessed, not checked by new: every request continuing a trace sets one
sub with_propagation_context ($self, $context) {
  return bless {
    _context => $context,
    defined $self->{owner} ? (owner => Sentry::Internal::Process->id) : (),
    },
    ref $self;
}

# Without the trace, but the owner: the next one read is new
sub cleared ($self) {
  return ref($self)->new(owner => $self->{owner});
}

# Shares the trace, not the owner: itself, unless it has one. Blessed, not
# checked by new: every request clones the process's.
sub clone ($self) {
  return $self if defined $self->{_context} && !defined $self->{owner};
  my $context = $self->propagation_context;
  return
    defined $self->{owner} ? bless({ _context => $context }, ref $self) : $self;
}

# Of the scope events are captured with: the isolation scope's
sub merged ($class, $isolation) {
  return $isolation->trace_state;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::TraceState - Internal: the trace of a scope

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
propagation context of a L<Sentry::Scope>, and for the process's
isolation scope the process it belongs to: a forked child gets a trace
of its own, unless the parent continued one.

=head1 METHODS

=head2 of_process

The trace state of the process's isolation scope.

=head2 propagation_context

The trace, made when first read.

=head2 with_propagation_context

A trace state with the trace given, and the owner of this one.

=head2 owner

The process the trace belongs to, if it is the process's.

=head2 cleared

A trace state without the trace, whose next one read is new, with the
owner of this one.

=head2 clone

A trace state sharing the trace, without owner: itself, unless it has
one.

=head2 merged

  my $state = Sentry::Internal::Scope::TraceState->merged($isolation_scope);

The trace state of the scope events are captured with: the trace of the
isolation scope.

=cut
