package Sentry::Hub::Scope;
use Mojo::Base -base, -signatures;

use Scalar::Util    qw(blessed);
use Sentry::Logger  qw(logger);
use Sentry::Options ();
use Sentry::Severity;
use Sentry::Tracing::Span;
use Sentry::Tracing::SpanId  ();
use Sentry::Tracing::TraceId ();
use Sentry::Util             qw(merge);
use Time::HiRes              qw(time);
use Try::Tiny                qw(catch try);

# Circular: the hub holds scopes
require Sentry::Hub;

has breadcrumbs            => sub { [] };
has contexts               => sub { {} };
has error_event_processors => sub { [] };
has event_processors       => sub { [] };
has extra                  => sub { {} };
has fingerprint            => sub { [] };
has level                  => undef;
has span                   => undef;
has tags                   => sub { {} };
has transaction_name       => undef;
has user                   => undef;

# Links the errors of a unit of work (e.g. a request) that has no span.
# Copies of the scope stay in the trace; integrations call
# set_new_propagation_context where a new unit of work begins.
has propagation_context => sub { _new_propagation_context() };

sub set_span ($self, $span) {
  $self->span($span);
  return $self;
}

sub set_user ($self, $user) {
  $self->user($user);
}

sub set_extra ($self, $name, $value) {
  $self->extra->{$name} = $value;
}

sub set_extras ($self, $extras) {
  $self->extra({ $self->extra->%*, $extras->%* });
}

sub set_tag ($self, $key, $value) {
  $self->tags->{$key} = $value;
}

sub set_tags ($self, $tags) {
  $self->tags({ $self->tags->%*, $tags->%* });
}

sub set_context ($self, $key, $context = undef) {
  if (not defined $context) {
    delete $self->contexts->{$key};
  } else {
    $self->contexts->{$key} = $context;
  }

  # $self->_notify_scope_listeners();

  return $self;
}

sub set_level ($self, $level) {
  $self->level($level);
}

sub set_transaction_name ($self, $name) {
  $self->transaction_name($name);
  return $self;
}

sub get_span ($self) {
  return $self->span;
}

sub set_fingerprint ($self, $fingerprint) {
  $self->fingerprint($fingerprint);
}

sub add_event_processor ($self, $event_processor) {
  push $self->event_processors->@*, $event_processor;
}

sub add_error_processor ($self, $error_event_processor) {
  push $self->error_event_processors->@*, $error_event_processor;
}

# Keeps the event processors, like other Sentry SDKs: they are set up by
# integrations, not by the application
sub clear ($self) {
  delete $self->@{
    qw(breadcrumbs contexts extra fingerprint level propagation_context span
      tags transaction_name user)
  };
  return $self;
}

# Breadcrumbs added directly to a scope (e.g. in configure_scope) get the
# same treatment as those of Sentry::SDK->add_breadcrumb: before_breadcrumb
# may have to scrub personal data
sub add_breadcrumb ($self, $breadcrumb, $hint = undef) {
  my $options = _client_options();
  $breadcrumb = { timestamp => time, $breadcrumb->%* };

  if (my $before_breadcrumb = $options->{before_breadcrumb}) {
    $breadcrumb = try {
      $before_breadcrumb->($breadcrumb, $hint // {});
    } catch {
      logger->error("before_breadcrumb failed, dropping the breadcrumb: $_");
      undef;
    };
    return $self unless $breadcrumb;
  }

  my $breadcrumbs = $self->breadcrumbs;
  push $breadcrumbs->@*, $breadcrumb;

  my $max_breadcrumbs = $options->{max_breadcrumbs}
    // ($ENV{SENTRY_MAX_BREADCRUMBS}
      || Sentry::Options->default('max_breadcrumbs'));
  splice $breadcrumbs->@*, 0, $breadcrumbs->@* - $max_breadcrumbs
    if $breadcrumbs->@* > $max_breadcrumbs;

  return $self;
}

sub set_new_propagation_context ($self) {
  $self->propagation_context(_new_propagation_context());
  return $self;
}

sub _new_propagation_context () {
  return {
    span_id  => Sentry::Tracing::SpanId->generate,
    trace_id => Sentry::Tracing::TraceId->generate,
  };
}

# Ids as plain strings: events are data for before_send and JSON encoders
sub _plain ($context) {
  return {
    map { ($_ => blessed $context->{$_} ? "$context->{$_}" : $context->{$_}) }
      keys $context->%*
  };
}

sub _client_options () {
  my $client = Sentry::Hub->get_current_hub->client;
  return $client ? $client->get_options : {};
}

sub clear_breadcrumbs ($self) {
  $self->breadcrumbs([]);
  return $self;
}

# Applies fingerprint from the scope to the event if there's one,
# uses message if there's one instead or get rid of empty fingerprint
sub _apply_fingerprint ($self, $event) {
  my $fingerprint = $event->{fingerprint} // [];
  $fingerprint = [$fingerprint] if ref $fingerprint ne 'ARRAY';

  my @merged = ($fingerprint->@*, $self->fingerprint->@*);

  if (@merged) {
    $event->{fingerprint} = \@merged;
  } else {
    delete $event->{fingerprint};
  }
}

# Applies the scope data to the given event object. This also applies the event
# processors stored in the scope internally. Some implementations might want to
# set a max breadcrumbs count here.
sub apply_to_event ($self, $event, $hint = undef) {
  merge($event, $self, 'extra')    if $self->extra;
  merge($event, $self, 'tags')     if $self->tags;
  merge($event, $self, 'user')     if $self->user;
  merge($event, $self, 'contexts') if $self->contexts;

  $event->{level}       = $self->level            if $self->level;
  $event->{transaction} = $self->transaction_name if $self->transaction_name;

  if ($self->span) {
    # Child spans (e.g. a template span) don't carry the request
    my $transaction = $self->span->transaction;
    my $request     = $self->span->request
      // ($transaction && $transaction->request);
    $event->{request} //= $request if $request;
  }

  # Errors outside of transactions are linked by the trace of the scope
  my $trace_context
    = $self->span
    ? $self->span->get_trace_context()
    : _plain($self->propagation_context);
  $event->{contexts}
    = { trace => $trace_context, ($event->{contexts} // {})->%* };

  $self->_apply_fingerprint($event);

  # Like sentry-python: transactions show spans, not breadcrumbs. Copies, so
  # that before_send can't change the breadcrumbs of the scope.
  $event->{breadcrumbs} = [
    ($event->{breadcrumbs} // [])->@*,
    map { +{ $_->%* } } $self->breadcrumbs->@*
    ]
    unless ($event->{type} // '') eq 'transaction';

  # Error processors first, like in sentry-python
  my @event_processors = (
    (
      ref $event->{exception} eq 'HASH'
      ? $self->error_event_processors->@*
      : ()
    ),
    get_global_event_processors()->@*,
    $self->event_processors->@*,
  );

  # A processor returning undef drops the event, so does a failing one
  foreach my $processor (@event_processors) {
    $event = try {
      $processor->($event, $hint);
    } catch {
      logger->error("An event processor failed, dropping the event: $_");
      undef;
    };
    return undef if !defined $event;
  }

  return $event;
}

# Copies the containers, not their content. A deep copy would also copy the
# span and, through its hub, the client, transport and user agent, on every
# push_scope.
sub clone ($self) {
  return Sentry::Hub::Scope->new(
    breadcrumbs            => [$self->breadcrumbs->@*],
    contexts               => { $self->contexts->%* },
    error_event_processors => [$self->error_event_processors->@*],
    event_processors       => [$self->event_processors->@*],
    extra                  => { $self->extra->%* },
    fingerprint            => [$self->fingerprint->@*],
    level                  => $self->level,
    propagation_context    => { $self->propagation_context->%* },
    span                   => $self->span,
    tags                   => { $self->tags->%* },
    transaction_name       => $self->transaction_name,
    user                   => $self->user && { $self->user->%* },
  );
}

my %CAPTURE_CONTEXT_SETTERS = (
  contexts => sub ($scope, $contexts) {
    $scope->set_context($_ => $contexts->{$_}) for keys $contexts->%*;
  },
  extra       => sub ($scope, $extra) { $scope->set_extras($extra) },
  fingerprint =>
    sub ($scope, $fingerprint) { $scope->set_fingerprint($fingerprint) },
  level => sub ($scope, $level) { $scope->set_level($level) },
  tags  => sub ($scope, $tags) { $scope->set_tags($tags) },
  user  => sub ($scope, $user) { $scope->set_user($user) },
);

sub update ($self, $capture_context) {
  for my $key (keys $capture_context->%*) {
    my $setter = $CAPTURE_CONTEXT_SETTERS{$key};

    # An unknown key must not cost us the whole event
    if (!$setter) {
      logger->warn("Ignoring unknown capture context key '$key'");
      next;
    }

    $setter->($self, $capture_context->{$key});
  }
  return $self;
}

sub get_global_event_processors () {
  state $processors = [];
  return $processors;
}

sub add_global_event_processor ($processor) {
  push get_global_event_processors()->@*, $processor;
}

1;
