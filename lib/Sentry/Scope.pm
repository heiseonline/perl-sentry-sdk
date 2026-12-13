package Sentry::Scope;
use Sentry::Internal::Base -base;

use Carp                                          ();
use List::Util                                    qw(all first);
use Sentry::Attachment                            ();
use Sentry::Client::NoOp                          ();
use Sentry::Internal::CallContext::Epoch          ();
use Sentry::Internal::Client::Cores               ();
use Sentry::Internal::Logger                      qw(logger);
use Sentry::Internal::Process                     ();
use Sentry::Internal::Scope::Fields               ();
use Sentry::Internal::Scope::ToEvent              ();
use Sentry::Internal::Scope::Trace                ();
use Sentry::Internal::Scope::TraceState           ();
use Sentry::Internal::Scope::UnitOfWork           ();
use Sentry::Internal::Tracing::PropagationContext ();
use Sentry::Internal::Tracing::SpanStart          ();
use Sentry::Internal::Try                         qw(try_catch);
use Sentry::Scope::Context                        ();
use Sentry::Severity                              ();
use Sentry::Internal::TransactionSource           ();

# with_isolation_scope and use_scopes wrap calls of the application: croak
# and carp report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/

# A facade: its data and how clones and events treat it is
# Sentry::Internal::Scope::Fields, the rest is in the modules it calls.
# New logic goes there, not here.
{
  my %declarations = Sentry::Internal::Scope::Fields::declarations();
  has $_ => $declarations{$_}->%* for sort keys %declarations;
}

my $Global_scope;
reset_scopes();

sub get_global_scope ($class) { return $Global_scope }

sub get_isolation_scope ($class) {
  return Sentry::Scope::Context->active->isolation;
}

sub get_current_scope ($class) {
  return Sentry::Scope::Context->active->current;
}

# Never undef: callers need no check, and capturing without client costs
# nothing. The global scope has a client from the start; the fallback is
# for an application setting none on it, made each time: in global
# destruction, where callbacks (e.g. of objects destroyed) may still ask,
# perl may have destroyed the scopes and a kept one already.
sub get_client ($class) {
  my $context = Sentry::Scope::Context->active
    // return ($Global_scope && $Global_scope->client)
    // Sentry::Client::NoOp->new;
  return $context->current->client // $context->isolation->client
    // $Global_scope->client // Sentry::Client::NoOp->new;
}

# A unit of work of its own, which clones (e.g. the scopes of Coro threads)
# share, see Sentry::Internal::Scope::UnitOfWork. The process's isolation
# scope gets one only for a request served in it (CGI). %data: request
# and session, in place of those of the unit of work before.
sub start_unit_of_work ($self, %data) {
  $self->{unit_of_work} = $self->unit_of_work->begun(%data);
  return $self;
}

# Of the unit of work, see Sentry::Internal::Scope::UnitOfWork
# Without making a unit of work: events read them from every scope in
# effect
sub request ($self) {
  my $unit = $self->{unit_of_work} or return undef;
  return $unit->request;
}

sub session ($self) {
  my $unit = $self->{unit_of_work} or return undef;
  return $unit->session;
}

sub integration_data ($self) { $self->unit_of_work->integration_data }

sub unit_of_work ($self) {
  return $self->{unit_of_work} //= Sentry::Internal::Scope::UnitOfWork->new;
}

sub set_session ($self, $session) {
  $self->unit_of_work->set_session($session);
  return $self;
}

# The span of the current scope, or of the scopes below it
sub get_active_span ($class) {
  my $context = Sentry::Scope::Context->active;
  return first {defined} map { $_->span } $context->current,
    $context->isolation, $Global_scope;
}

sub with_scope ($class, $cb) {
  my $active  = Sentry::Scope::Context->active;
  my $context = Sentry::Scope::Context->new(
    isolation => $active->isolation,
    current   => $active->current->clone
  );
  return Sentry::Scope::Context->run($context, $cb, $context->current);
}

# Clones the current scope as well: data of the current scope must not
# leak out of the isolated unit of work either
# Spec: foundations/state-management/scopes/#isolation-scope
sub with_isolation_scope ($class, $cb) {
  my $context   = Sentry::Scope::Context->active->clone;
  my $isolation = $context->isolation;
  $isolation->start_unit_of_work;
  return Sentry::Scope::Context->run($context, $cb, $isolation);
}

sub use_scopes ($class, $isolation, $current, $cb) {
  return Sentry::Scope::Context->run(
    Sentry::Scope::Context->new(isolation => $isolation, current => $current),
    $cb
  );
}

sub bind_scopes ($class, $cb) {
  return Sentry::Scope::Context->bind($cb);
}

# Fresh scopes in place of those in effect, see Sentry::Test
sub reset_scopes ($class = __PACKAGE__) {
  Sentry::Internal::CallContext::Epoch::advance();
  # Spec: foundations/state-management/scopes/#global-scope
  $Global_scope = Sentry::Scope->new(client => Sentry::Client::NoOp->new);
  Sentry::Scope::Context->replace(Sentry::Scope::Context->new(
    isolation => Sentry::Scope->new(
      trace_state  => Sentry::Internal::Scope::TraceState->of_process,
      unit_of_work => Sentry::Internal::Scope::UnitOfWork->new,
    ),
    current => Sentry::Scope->new
  ));
  return;
}

# For Sentry::Test, which restores the global scope after a case. Returns
# the one before.
sub replace_global_scope ($class, $scope) {
  my $previous = $Global_scope;
  $Global_scope = $scope;
  Sentry::Internal::CallContext::Epoch::advance();
  return $previous;
}

# The global scope always has one
# Spec: foundations/state-management/scopes/#spec-global-scope
sub set_client ($self, $client) {
  $self->{client} = $client
    // ($self == $Global_scope ? Sentry::Client::NoOp->new : undef);
  Sentry::Internal::CallContext::Epoch::advance();
  return $self;
}

sub set_span ($self, $span) {
  $self->{span} = $span;
  return $self;
}

# The id as text, as Sentry keeps it: the JSON codecs would write digits
# perl also holds as number as number
sub set_user ($self, $user) {
  $user = { $user->%*, id => "$user->{id}" }
    if ref $user eq 'HASH' && defined $user->{id} && !ref $user->{id};
  $self->{user} = $user;
  $self->session->set_user($user) if $self->session;
  return $self;
}

sub set_extra ($self, $name, $value) {
  $self->extra->{$name} = $value;
  return $self;
}

sub set_extras ($self, $extras) {
  $self->{extra} = { $self->extra->%*, $extras->%* };
  return $self;
}

# See Sentry::Internal::Scope::Attributes
sub set_attribute ($self, $key, $value) {
  $self->attributes->set($key, $value);
  return $self;
}

sub set_attributes ($self, $attributes) {
  $self->attributes->set_all($attributes);
  return $self;
}

sub remove_attribute ($self, $key) {
  $self->attributes->remove($key);
  return $self;
}

sub set_tag ($self, $key, $value) {
  $self->tags->{$key} = $value;
  return $self;
}

sub set_tags ($self, $tags) {
  $self->{tags} = { $self->tags->%*, $tags->%* };
  return $self;
}

sub set_context ($self, $key, $context = undef) {
  if (not defined $context) {
    delete $self->contexts->{$key};
  } else {
    $self->contexts->{$key} = $context;
  }
  return $self;
}

sub set_level ($self, $level) {
  $self->{level} = $level;
  return $self;
}

# The name is the root span's: renaming only what events of this scope get
# would leave the span tree, and the source Sentry groups it by, behind.
# Integrations keep a name with source custom.
sub set_transaction_name ($self, $name, $source = undef) {
  $source
    = defined $name ? Sentry::Internal::TransactionSource->of($source) : undef;
  $self->{transaction_name}   = $name;
  $self->{transaction_source} = $source && $source->value;
  my $root = defined $name && $self->_root_span;
  $root->set_name($name, $source) if $root;
  return $self;
}

# For Sentry::Instrumentation::Web::Request, which names the root span of
# the request itself: the name of its span, for the events of this scope.
# $source: a Sentry::Internal::TransactionSource.
sub adopt_transaction_name ($self, $name, $source) {
  $self->{transaction_name}   = $name;
  $self->{transaction_source} = $source->value;
  return $self;
}

# The root span of this scope's span. What is set on the isolation scope in
# effect belongs to the whole unit of work, e.g. the request, whose root is
# the active span's, as for its events.
sub _root_span ($self) {
  my $span
    = $self == Sentry::Scope->get_isolation_scope
    ? Sentry::Scope->get_active_span
    : $self->span;
  return $span && $span->root_span;
}

sub get_span ($self) {
  return $self->span;
}

sub set_fingerprint ($self, $fingerprint) {
  $self->{fingerprint} = $fingerprint;
  return $self;
}

sub add_event_processor ($self, $event_processor) {
  push $self->event_processors->@*, $event_processor;
  return $self;
}

sub add_error_processor ($self, $error_event_processor) {
  push $self->error_event_processors->@*, $error_event_processor;
  return $self;
}

# Arguments of Sentry::Attachment, or one. Dies on wrong arguments.
sub add_attachment ($self, $attachment) {
  push $self->attachments->@*, Sentry::Attachment->from($attachment);
  return $self;
}

sub clear_attachments ($self) {
  delete $self->{attachments};
  return $self;
}

# Keeps the event processors: they are set up by integrations, not by the
# application. Spec: foundations/state-management/scopes/#scope-data-methods
sub clear ($self) {
  Sentry::Internal::Scope::Fields::clear($self);
  return $self;
}

# Breadcrumbs added directly to a scope (e.g. in configure_scope) get the
# same treatment as those of Sentry::SDK->add_breadcrumb, see
# Sentry::Internal::Scope::Breadcrumbs
sub add_breadcrumb ($self, $breadcrumb, $hint = undef) {
  my $client = $self->_client;
  $self->breadcrumb_buffer->add($breadcrumb, $hint, $client->get_options)
    if $client->is_active;
  return $self;
}

# By the options of the client given, e.g. that of the call an integration
# records the breadcrumb of. None while it is not active, as the spec says.
sub add_breadcrumb_by ($self, $client, $breadcrumb, $hint = undef) {
  $self->breadcrumb_buffer->add($breadcrumb, $hint, $client->get_options)
    if $client->is_active;
  return $self;
}

# A copy of the breadcrumbs of this scope, oldest first
sub breadcrumbs ($self) {
  my $buffer = $self->{breadcrumb_buffer} or return [];
  return $buffer->items;
}

sub add_feature_flag ($self, $flag, $result) {
  $self->feature_flags->set($flag, $result);
  return $self;
}

sub clear_feature_flags ($self) {
  $self->feature_flags->clear;
  return $self;
}

# Events get the breadcrumbs of all scopes in effect, so clearing the ones
# of this scope alone would not do: those the global and isolation scope
# hold now are hidden from the events of this scope (and its clones), too.
# Breadcrumbs added later show up again.
sub clear_breadcrumbs ($self) {
  my @below
    = grep {defined}
    map { $_->{breadcrumb_buffer} } grep { $_ != $self } $Global_scope,
    Sentry::Scope->get_isolation_scope;

  # Every request clears: no buffer is made where nothing is to clear
  return $self if !$self->{breadcrumb_buffer} && all { $_->is_empty } @below;
  $self->breadcrumb_buffer->clear(@below);
  return $self;
}

# See Sentry::Internal::Scope::TraceState
sub trace_state ($self) {
  return $self->{trace_state} //= Sentry::Internal::Scope::TraceState->new;
}

sub propagation_context ($self) {
  return ($self->{trace_state} // $self->trace_state)->propagation_context;
}

sub set_propagation_context ($self, $context) {
  $self->{trace_state} = $self->trace_state->with_propagation_context($context);
  return $self;
}

sub set_new_propagation_context ($self) {
  return $self->set_propagation_context(
    Sentry::Internal::Tracing::PropagationContext->new);
}

sub continue_trace ($self, $headers) {
  my $core = Sentry::Internal::Client::Cores->of($self->_client);
  return $self->set_propagation_context(
    Sentry::Internal::Scope::Trace::continued($headers, $core));
}

# Deprecated: the spec has no such API, and the SDK no longer calls it.
# The baggage of Sentry::SDK->get_baggage carries the context.
{
  my $warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::Scope: dynamic_sampling_context_of warned about',
    sub { undef $warned }
  );

  sub dynamic_sampling_context_of ($self, $trace_id) {
    chomp(
      my $warning = Carp::shortmess(
            'Sentry::Scope->dynamic_sampling_context_of is deprecated and will'
          . ' be removed; Sentry::SDK->get_baggage carries the dynamic sampling'
          . ' context'
      )
    );
    logger->warn($warning) if !$warned++;
    return Sentry::Internal::Scope::Trace::dynamic_sampling_context_of($self,
      Sentry::Internal::Client::Cores->of($self->_client), $trace_id);
  }
}

# The trace of the code running now, as trace_propagation tells it
sub trace_id ($class) {
  return $class->_active_trace->get_trace_context->{trace_id};
}

sub trace_ids ($self) {
  return Sentry::Internal::Scope::Trace::ids($self,
    $self->_client->get_options);
}

# The sentry-trace header and the dynamic sampling context for an
# outgoing request: of $span (e.g. the span of the request) or the active
# span, or of the propagation context of the isolation scope. $core: of
# the client of the call sending it (its options), else the one in effect.
sub trace_propagation (
  $class,
  $span = undef,
  $core = Sentry::Internal::Client::Cores->current
) {
  my $trace = $class->_active_trace($span, $core->get_options);
  return ($trace->to_trace_parent($core),
    $trace->dynamic_sampling_context($core));
}

sub _active_trace (
  $class,
  $span = undef,
  $options = $class->get_client->get_options
) {
  return Sentry::Internal::Scope::Trace::of(
    $options,
    $span // $class->get_active_span,
    Sentry::Scope->get_isolation_scope->propagation_context
  );
}

# The client of this scope, or the one in effect: also in place of the
# NoOp client the global scope has until init
sub _client ($self) {
  my $client = $self->client;
  return $client if $client && ($self != $Global_scope || $client->is_active);
  return Sentry::Scope->get_client;
}

sub capture_message ($self, $message, $level = undef, $hint = undef) {
  return $self->_remember_event_id($self->_capture(
    capture_message => $message,
    $level // Sentry::Severity::INFO, $hint
  ));
}

sub capture_exception ($self, $exception, $hint = undef) {
  return $self->_remember_event_id(
    $self->_capture(capture_exception => $exception, $hint));
}

sub capture_event ($self, $event, $hint = undef) {
  return $self->_remember_event_id(
    $self->_capture(capture_event => $event, $hint));
}

# With the client of the call the event belongs to, e.g. the failed
# response of a request a call started before the client changed
sub capture_event_by ($self, $client, $event, $hint = undef) {
  return $self->_remember_event_id($self->_call_client(
    $client, \&_merged, capture_event => $event, $hint));
}

# Feedback is no event the user could refer to in feedback
sub capture_feedback ($self, $feedback, $hint = undef) {
  return $self->_capture(capture_feedback => $feedback, $hint);
}

# Logs and metrics with what they take of the scopes in effect
sub capture_log ($self, $log) {
  $self->_call_client($self->_client, \&_telemetry_scope, capture_log => $log);
  return;
}

sub capture_metric ($self, $metric) {
  $self->_call_client($self->_client, \&_telemetry_scope,
    capture_metric => $metric);
  return;
}

# A span that ended, with the data of the scopes in effect. Event
# processors never see it (see capture_span of the client core).
# By the client of the call that started it, see Sentry::Tracing::Span
sub capture_span ($self, $span) {
  $self->_call_client($span->client, \&_span_scope, capture_span => $span);
  return;
}

# Returns what the client returns, i.e. the event id unless the event was
# dropped
sub _capture ($self, $method, @args) {
  return $self->_call_client($self->_client, \&_merged, $method, @args);
}

# Calls the client with the scope $merge makes. Capturing must never break
# the application. Scalar context: a client returning an empty list (e.g. a
# mock) means no event id.
sub _call_client ($self, $client, $merge, $method, @args) {
  return undef if !$client->is_active;

  return scalar try_catch(
    sub { $client->$method(@args, $self->$merge($client)) },
    sub ($error) {
      logger->error("Calling $method on the client failed: $error");
      return undef;
    }
  );
}

sub _remember_event_id ($self, $event_id) {
  Sentry::Scope->get_isolation_scope->{last_event_id} = $event_id
    if defined $event_id;
  return $event_id;
}

# Where a new unit of work begins in the scope, e.g. the next request of a
# persistent process: its last event is not the request's
sub forget_last_event_id ($self) {
  delete $self->{last_event_id};
  return $self;
}

# The data of the global, the isolation and this scope, in this order of
# precedence: the scope events are captured with
sub _merged ($self, $client) {
  return $self->_merged_attributes($client,
    Sentry::Internal::Scope::Fields::merged_names());
}

# Logs may come by the thousand: only what they take of the scopes, the
# attributes, the trace, the user and the request (whose session cookie is
# scrubbed)
sub _telemetry_scope ($self, $client) {
  return $self->_merged_attributes($client,
    qw(attributes client trace_state span user unit_of_work));
}

# What spans take of the scopes: the root span all of them, see
# Sentry::Internal::Client::Spans
sub _span_scope ($self, $client) {
  return $self->_merged_attributes($client,
    qw(attributes client contexts unit_of_work user));
}

# The name of the session cookie of the request being served, if its
# framework tells it; none otherwise
sub session_cookie ($self) {
  my $unit    = $self->{unit_of_work};
  my $request = $unit    && $unit->request;
  my $data    = $request && $request->data;
  return $data ? grep {defined} $data->session_cookie : ();
}

sub _merged_attributes ($self, $client, @names) {
  my $isolation = Sentry::Scope->get_isolation_scope;
  return Sentry::Scope->new(Sentry::Internal::Scope::Fields::merged(
    [$Global_scope, $isolation, $self],
    $client, $isolation, @names
  ));
}

# See Sentry::Internal::Tracing::SpanStart
sub start_span ($self, $options) {
  return Sentry::Internal::Tracing::SpanStart::start($self, $options);
}

# See Sentry::Internal::Scope::ToEvent
sub apply_to_event ($self, $event) {
  return Sentry::Internal::Scope::ToEvent::apply($self, $event, $self->_client);
}

# Copies the containers, not their content. A deep copy would also copy the
# span and the client, with its transport and user agent, on every clone.
sub clone ($self) {
  return Sentry::Scope->new(Sentry::Internal::Scope::Fields::cloned($self));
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

my @Global_event_processors;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  'Sentry::Scope: global event processors',
  sub { @Global_event_processors = () }
);

sub get_global_event_processors () {
  return \@Global_event_processors;
}

sub add_global_event_processor ($processor) {
  push get_global_event_processors()->@*, $processor;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Scope - Data attached to events, and the scopes in effect

=head1 SYNOPSIS

  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_tag(tenant => 'acme');
  });

  Sentry::SDK->with_scope(sub ($scope) {
    $scope->set_context(order => { id => 42 });
    Sentry::SDK->capture_message('order failed');
  });

=head1 DESCRIPTION

A scope holds the data that is attached to events. The global, the
isolation and the current scope are in effect at any time, see
L<Sentry::SDK/"SCOPES">. Applications usually get scopes from
L<Sentry::SDK>; the class methods below are the same functions for code
that must not depend on L<Sentry::SDK> being unmocked.

=head1 CLASS METHODS

=head2 get_global_scope, get_isolation_scope, get_current_scope

  my $scope = Sentry::Scope->get_current_scope;

The scopes in effect.

=head2 get_client

The client of the current, else the isolation, else the global scope,
which has a L<Sentry::Client::NoOp> until L<Sentry::SDK/"init"> replaces
it; a L<Sentry::Client::NoOp> as well if none has one.

=head2 get_active_span

The span of the current, else the isolation, else the global scope.

=head2 with_scope, with_isolation_scope

See L<Sentry::SDK/"with_scope"> and L<Sentry::SDK/"with_isolation_scope">.

=head2 use_scopes

  my ($isolation, $current)
    = (Sentry::Scope->get_isolation_scope, Sentry::Scope->get_current_scope);

  $loop->on(event => sub {
    Sentry::Scope->use_scopes($isolation, $current, sub {
      Sentry::SDK->capture_message('done');
    });
  });

Runs the callback with the given scopes in effect, e.g. a callback of
non-blocking code in the scopes of the code that registered it. Returns the
callback's result and rethrows its exceptions; dies unless given two
L<Sentry::Scope> objects. See L<Sentry::Scope::Context/"run">.

=head2 trace_propagation

  my ($sentry_trace, $sampling_context)
    = Sentry::Scope->trace_propagation($span, $core);

Internal, for HTTP client integrations (see
L<Sentry::Instrumentation::HttpClient/"propagate_trace">): the C<sentry-trace> value
and the dynamic sampling context of C<$span> or the active span while
tracing is enabled, else of the trace of the isolation scope, under the
client of C<$core> (by default the client in effect).

=head2 trace_id

The id of the trace of the code running now: of the active span while
tracing is enabled, else of the isolation scope.

=head2 bind_scopes

  Mojo::IOLoop->singleton->reactor->io(
    $handle => Sentry::Scope->bind_scopes(sub ($reactor, $writable) { ... }));

Returns a callback that calls the given one with the scopes in effect now,
whenever and wherever it is called, and passes its arguments and result.
L<Sentry::Integration::MojoIOLoop> does this for promises, timers and user
agent callbacks. The same as L<Sentry::Scope::Context/"bind">.

=head1 ATTRIBUTES

Read-only: the methods below set them. C<attachments>, C<attributes> (a
C<Sentry::Internal::Scope::Attributes>), C<breadcrumbs> (a copy),
C<client>, C<contexts>, C<error_event_processors>, C<event_processors>,
C<extra>, C<feature_flags> (a L<Sentry::FeatureFlags>), C<fingerprint>,
C<last_event_id>, C<level>, C<propagation_context>, C<request>, C<session>
(of L<Sentry::SDK/"RELEASE HEALTH">), C<span>, C<tags>,
C<transaction_name>, C<transaction_source> (see L</set_transaction_name>)
and C<user>. They hold the data of this scope only; events get the data of
all scopes in effect. C<< Sentry::SDK->get_isolation_scope->transaction_source >>
tells whether the application named the request (C<custom>), also when its
root span is not recorded.

C<integration_data> holds what integrations keep for the unit of work, by
package; internal to them. Internal to the SDK, the collaborators holding
the data with how clones and events treat it: C<breadcrumb_buffer> (a
C<Sentry::Internal::Scope::Breadcrumbs>), C<trace_state> (a
C<Sentry::Internal::Scope::TraceState>: the trace, and for the process's
isolation scope the process it belongs to) and C<unit_of_work> (a
C<Sentry::Internal::Scope::UnitOfWork>: request, session and integration
data, which clones share).

=head1 METHODS

=head2 breadcrumbs, request, session, integration_data

Readers of the data under L</ATTRIBUTES> that collaborators of the scope
hold: C<breadcrumbs> a copy of the breadcrumbs of this scope, the others
those of its unit of work.

=head2 trace_state, unit_of_work

Internal: the collaborators, see L</ATTRIBUTES>. Made when first read.

=head2 set_tag, set_tags, set_extra, set_extras, set_context, set_user, set_level, set_fingerprint, set_span

  $scope->set_tag(tenant => 'acme')->set_user({ id => 42 });

Set data of the scope and return it. C<set_context> with C<undef> removes
the context.

=head2 set_attribute, set_attributes, remove_attribute

  $scope->set_attribute('app.tenant' => 'acme');
  $scope->set_attributes({
    'app.feature.enabled' => \1,
    'app.cache.size' => { value => 512, unit => Sentry::Unit::KIBIBYTE },
  });
  $scope->remove_attribute('app.tenant');

Set and remove the
L<attributes|https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/>
of the logs, metrics and spans captured while the scope is in effect, and
return the scope. Values are strings, numbers, booleans and lists of one
of them, or a hash of C<value> and C<unit> (see L<Sentry::Unit>), like
the attributes of L<Sentry::Logs>; empty values are not sent. C<undef>
removes an attribute. The attributes of the global, the isolation and the
current scope apply, in this order of precedence, and those given with a
log, metric or span take precedence over all of them
(L<scope precedence|https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#scope-precedence>);
the attributes the SDK sets by default give way to them, but for those
of the protocol (C<sentry.sdk.*>, C<sentry.segment.*>,
C<sentry.trace_lifecycle>, C<sentry.timestamp.sequence>), which scopes do
not replace. Hooks such as
L<Sentry::SDK/"before_send_log"> see the values as they were set.
L</clear> removes them. Events do not get them.

=head2 set_client

  Sentry::SDK->with_scope(sub ($scope) {
    $scope->set_client(Sentry::Client::NoOp->new);
    ...;    # captures nothing
  });

Sets the client of the scope, which takes precedence over those of the
scopes below it (see L<Sentry::SDK/"get_client">), and returns the scope.
Clients are created by L<Sentry::SDK/"init"> only (C<< Sentry::Client->new >>
is internal): this is for putting an existing client, or a
L<Sentry::Client::NoOp> to capture nothing, on a scope.

=head2 set_transaction_name

  $scope->set_transaction_name($name, $source);

Names the events captured in the scope (errors, messages) and renames the
root span of its span, with C<$source> (default C<custom>; see
L<Sentry::Tracing::Span/"name_source">). The isolation scope in effect
renames the root span of the current scope: the request's, while serving
one. Events in a recorded span get the name of its root span, other events
the name of the scope; root spans keep their own name otherwise. The
framework integrations keep a C<custom> name, and a
C<route> name over their names after components (e.g. run modes) or URLs.
A name set before the request began (e.g. in C<setup> of a
L<CGI::Application> served as plain CGI) does not apply: each request
starts unnamed. With C<undef>, removes the name of the scope.

=head2 get_span

The span of this scope.

=head2 add_breadcrumb

  $scope->add_breadcrumb(\%breadcrumb, \%hint);

Like L<Sentry::SDK/"add_breadcrumb">, but adds to this scope.

=head2 add_breadcrumb_by

  $scope->add_breadcrumb_by($client, \%breadcrumb, \%hint);

Internal: like C<add_breadcrumb>, by the options of the client given
(C<before_breadcrumb>, C<max_breadcrumbs>), e.g. that of the call an
integration records.

=head2 add_feature_flag

  $scope->add_feature_flag('new-checkout' => !!1);

Records the result of a feature flag in this scope (see
L<Sentry::FeatureFlags>) and returns the scope. Unlike
L<Sentry::SDK/"add_feature_flag">, it leaves the active span alone.
Results that are no boolean are ignored with a warning, see there.

=head2 clear_feature_flags

  Sentry::Scope->get_isolation_scope->clear_feature_flags;

Forgets the feature flags recorded in this scope, not those of other
scopes, and returns the scope.

=head2 clear_breadcrumbs

Removes the breadcrumbs of this scope and hides those the global and
isolation scope hold at that moment from the events of this scope and its
clones. Breadcrumbs added later show up.

=head2 clear

Resets the data of the scope (including C<clear_breadcrumbs>), keeping the
event processors.

=head2 add_event_processor, add_error_processor

  $scope->add_event_processor(sub ($event, $hint) { ...; return $event });

Event processors get every event captured in the scope and return it,
changed or not, or C<undef> to drop it. Error processors only get events
with an exception and run first. A processor that dies or returns no
event drops the event, with an error in the log (client report reason
C<callback_error>), as the
L<spec|https://develop.sentry.dev/sdk/foundations/client/hooks/#callback-error-isolation>
says. This holds for global event processors and
L<Sentry::Integration::Base/"process_event"> as well.

=head2 propagation_context, set_propagation_context

The trace of the scope's unit of work, for the SDK's integrations. The
isolation scope of the process, outside of requests and other units of
work, has a trace per process: a forked child (e.g. a prefork worker)
starts its own, unless the parent continued one (e.g. from
C<SENTRY_TRACE>).

=head2 set_new_propagation_context

Starts a new trace for errors outside of spans. Integrations call
it on the isolation scope where a unit of work begins.

=head2 continue_trace

  $isolation_scope->continue_trace(\%headers);

Continues the trace of the C<sentry-trace> and C<baggage> headers, or
starts a new one if there is no valid one; see
L<Sentry::SDK/"continue_trace">.

=head2 clone

A shallow copy of the scope: its lists and hashes (tags, contexts,
breadcrumbs, feature flags etc.) are copied one level deep, their values
(e.g. a single context or breadcrumb), the span and the client are shared.

=head2 capture_message, capture_exception, capture_event, capture_feedback

  $scope->capture_exception($exception, \%hint);
  $scope->capture_message($message, $level, \%hint);

Captures with this scope as current scope, with its client (see
L</set_client>), else the one in effect (see L</get_client>).
L<Sentry::SDK/"capture_exception"> etc. call them on the current scope. The message is text or a
L<Sentry::LogEntry>.

=head2 capture_event_by

  $scope->capture_event_by($client, \%event, \%hint);

Internal: like C<capture_event>, with the client given instead of the
scope's. Integrations capture what a call carries on after it started
(e.g. the failed response of a non-blocking request) by the client the
call started with, even if the application changed the client meanwhile.

=head2 capture_span

Internal: L<Sentry::Tracing::Span/"end"> calls it with the span ended, in
the scopes the span was started in, to send it with their release,
environment, user and request.

=head2 capture_log, capture_metric

  $scope->capture_log({ level => 'info', body => 'Order placed' });
  $scope->capture_metric({ type => 'counter', name => 'orders', value => 1 });

Capture a log or metric with the trace, span and user of the scopes in
effect, this one as current scope. L<Sentry::SDK/"logger"> and L<Sentry::SDK/"metrics"> call them
on the current scope.

=head2 add_attachment

  $scope->add_attachment({ path => '/var/log/myapp/last-job.log' });
  $scope->add_attachment(Sentry::Attachment->new(
    bytes => $dump, filename => 'state.json'));

Adds an attachment (a L<Sentry::Attachment> or the arguments of one), which
is sent with the error, message and feedback events captured while the
scope is in effect. Dies on wrong arguments. Returns the scope.

=head2 clear_attachments

Removes the attachments of the scope. Returns the scope.

=head2 trace_ids

  my ($trace_id, $span_id) = $scope->trace_ids;

Internal: the ids logs and metrics are linked by, the trace and the active
span (C<undef> without tracing or span).

=head2 session_cookie

  my @names = $scope->session_cookie;

The name of the session cookie of the request being served, if its
framework tells it (see L<Sentry::Instrumentation::Web::RequestData>), for the
scrubbing of what the SDK collects; an empty list otherwise.

=head2 start_span

  my $span = $scope->start_span({ name => 'resize images' });

Starts a span, a child of this scope's span if it has one, see
L<Sentry::SDK/"start_span">. An active span is the span of a fork of this
scope, which is in effect in its place if this scope is the current scope
in effect; this scope stays as it is.

=head2 start_unit_of_work

  $isolation->start_unit_of_work(request => $request, session => undef);

Internal. Of an isolation scope: a unit of work of its own begins in it
(e.g. a request), which its clones share; see C<unit_of_work> under
L</ATTRIBUTES>. It starts with the request and session of the one before,
but for those given.

=head2 set_session

Internal: the release health session the errors of the scope count for,
see C<Sentry::Internal::ReleaseHealth>.

=head2 adopt_transaction_name

  $isolation->adopt_transaction_name($name, $source);

Internal, for L<Sentry::Instrumentation::Web::Request>, which names the
root span of the request itself: names the events of the scope, unlike
L</set_transaction_name> leaving spans alone. C<$source> is a
C<Sentry::Internal::TransactionSource>.

=head2 forget_last_event_id

Internal: where a unit of work begins (e.g. the next request of a
persistent process), the last event of the scope is not its own.

=head2 apply_to_event

  my $event = $scope->apply_to_event(\%event);

Applies the data of this scope to an event and returns it. Its event
processors run in the steps of C<Sentry::Internal::Client::EventPipeline>, as do
the error processors and the global event processors.

=head2 dynamic_sampling_context_of

  my $context = $scope->dynamic_sampling_context_of($trace_id);

Deprecated, warns once and will be removed: the
L<spec|https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/>
has the dynamic sampling context sent as baggage and envelope header, not
handed out. L<Sentry::SDK/"get_baggage"> carries it for outgoing requests.

The dynamic sampling context of the trace C<apply_to_event> links events
by, if it is the trace of C<$trace_id> (else C<undef>).

=head2 update

  $scope->update({ tags => { a => 1 }, level => 'warning' });

Applies a capture context (see L<Sentry::SDK/"capture_exception">).

=head1 FOR TESTS

For L<Sentry::Test> and the SDK's own tests; not for applications.

=head2 reset_scopes

  Sentry::Scope->reset_scopes;

Fresh scopes in place of those in effect, the global scope with a client
that does nothing.

=head2 replace_global_scope

  my $previous = Sentry::Scope->replace_global_scope($scope);

Makes C<$scope> the global scope and returns the one before.

=head1 FUNCTIONS

=head2 add_global_event_processor, get_global_event_processors

  Sentry::Scope::add_global_event_processor(sub ($event, $hint) { ...; $event });

Event processors for the events of all scopes and clients. The SDK's
integrations add none: they process the events of the clients using them
with L<Sentry::Integration::Base/"process_event">, which runs before the
global event processors.

=cut
