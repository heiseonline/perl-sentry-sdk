package Sentry::Scope;
use Sentry::Internal::Base -base;

use List::Util                                    qw(first);
use Sentry::Attachment                            ();
use Sentry::Internal::Clock                       ();
use Sentry::Internal::Process                     ();
use Sentry::Internal::Scope::Attributes           ();
use Sentry::Scope::Context                        ();
use Scalar::Util                                  qw(refaddr);
use Sentry::Client::NoOp                          ();
use Sentry::FeatureFlags                          ();
use Sentry::Internal::Logger                      qw(logger);
use Sentry::Severity                              ();
use Sentry::Options                               ();
use Sentry::Internal::Tracing::IgnoreSpans        qw(is_ignored_span);
use Sentry::Tracing::NoopSpan                     ();
use Sentry::Internal::Tracing::PropagationContext ();
use Sentry::Internal::Tracing::Sampling           qw(decide_sampling);
use Sentry::Tracing::Span                         ();
use Hash::Util::FieldHash                         qw(fieldhash);
use Sentry::Internal::Transport::ClientReports    ();
use Sentry::Internal::Util                        qw(merge);
use Sentry::Internal::Try                         qw(try_catch);
use sort 'stable';

# with_isolation_scope and use_scopes wrap calls of the application: croak
# and carp report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/

# The attributes, and how a clone, the scope events are captured with (see
# _merged) and clear treat each of them. The official SDKs list them in
# each of these places; one table keeps a new attribute from being
# forgotten in one.
#
# clone: hash or list (a copy of the container, not of its content), clone
#   (the value's clone method), share (the value itself), none (left out)
# merge: combine (the hashes of all scopes, later ones win), concat (the
#   lists of all scopes), last (the last defined value), none (left out),
#   or a code ref. Each is called with the name and the merge context:
#   the scopes (global, isolation, current; each once), the client and its
#   options, and the isolation scope.
# clear: whether clear removes it, or a method doing it
my %ATTRIBUTES = (
  attachments =>
    { default => sub { [] }, clone => 'list', merge => 'concat', clear => 1, },

  # Of logs, metrics and spans: a Sentry::Internal::Scope::Attributes
  attributes => {
    default => sub { Sentry::Internal::Scope::Attributes->new },
    clone   => 'clone',
    merge   => sub ($, $context) {
      Sentry::Internal::Scope::Attributes->merged(map { $_->attributes }
          $context->{scopes}->@*);
    },
    clear => 1,
  },
  breadcrumbs => {
    default => sub { [] },
    clone   => 'list',
    merge   => \&_merged_breadcrumbs,
    clear   => \&clear_breadcrumbs,
  },
  client => {
    clone => 'share',
    merge => sub ($, $context) { $context->{client} },
    clear => 0,
  },
  contexts =>
    { default => sub { {} }, clone => 'hash', merge => 'combine', clear => 1, },
  error_event_processors => {
    default => sub { [] },
    clone   => 'list',
    merge   => 'concat',
    clear   => 0,            # set up by integrations, not by the application
  },
  event_processors =>
    { default => sub { [] }, clone => 'list', merge => 'concat', clear => 0, },
  extra =>
    { default => sub { {} }, clone => 'hash', merge => 'combine', clear => 1, },
  feature_flags => {
    default => sub { Sentry::FeatureFlags->new },
    clone   => 'clone',
    merge   => sub ($, $context) {
      Sentry::FeatureFlags->merged(map { $_->feature_flags }
          $context->{scopes}->@*);
    },
    clear => 1,
  },
  fingerprint => {
    default => sub { [] },
    clone   => 'list',
    merge   => sub ($, $context) {
      (first { $_->@* }
          reverse map { $_->fingerprint } $context->{scopes}->@*) // [];
    },
    clear => 1,
  },
  last_event_id => { clone => 'share', merge => 'none', clear => 0 },
  level         => { clone => 'share', merge => 'last', clear => 1 },

  # The trace of the unit of work: the isolation scope's, see
  # propagation_context below
  propagation_context => {
    clone => 'share',
    merge => sub ($, $context) {
      $context->{isolation_scope}->propagation_context;
    },
    clear => 1,
  },

  # The request being served (see Sentry::Instrumentation::Web::Request),
  # set on the isolation scope by the web integrations. Events get its
  # request data.
  request => { clone => 'share', merge => 'last', clear => 0 },

  # Data of integrations and plugins for their unit of work, by package,
  # e.g. the callbacks CGI::Application::Plugin::Sentry gets per request.
  # Not part of events.
  integration_data =>
    { default => sub { {} }, clone => 'hash', merge => 'none', clear => 0, },

# The release health session (Sentry::Internal::Session) the errors of this scope
# count for, set on the isolation scope: of the program or the request
  session => { clone => 'share', merge => 'last', clear => 0 },

  span => { clone => 'share', merge => 'last', clear => 1 },
  tags =>
    { default => sub { {} }, clone => 'hash', merge => 'combine', clear => 1, },
  transaction_name => { clone => 'share', merge => 'last', clear => 1 },

  # How transaction_name was made (see set_transaction_name), also while
  # the root span is not recorded
  transaction_source => { clone => 'share', merge => 'last', clear => 1 },
  user               => { clone => 'hash',  merge => 'last', clear => 1 },

  # Breadcrumbs of the global and isolation scope that clear_breadcrumbs
  # hid from the events of this scope, by address. Holding them keeps the
  # address from being reused by a new breadcrumb.
  _hidden_breadcrumbs => {
    default => sub { {} },
    clone   => 'hash',
    merge   => 'none',
    clear   => 0,            # by clear_breadcrumbs
  },

# Set on the isolation scope of the process (outside of units of work):
# the process its trace belongs to (see Sentry::Internal::Process->id). Clones are
# units of work of their own.
  _trace_owner => { clone => 'none', merge => 'none', clear => 0 },
);

has $_ => $ATTRIBUTES{$_}{default} for sort keys %ATTRIBUTES;

my %CLONE = (
  hash  => sub ($value) { $value && { $value->%* } },
  list  => sub ($value) { [$value->@*] },
  clone => sub ($value) { $value->clone },
  share => sub ($value) {$value},
);

my %MERGE = (
  combine => sub ($name, $context) {
    +{ map { $_->$name->%* } $context->{scopes}->@* };
  },
  concat => sub ($name, $context) {
    [map { $_->$name->@* } $context->{scopes}->@*];
  },
  last => sub ($name, $context) {
    first {defined} reverse map { $_->$name } $context->{scopes}->@*;
  },
);

# A misspelt kind would leave the attribute out of clones, or fail only at
# the first event
for my $name (sort keys %ATTRIBUTES) {
  my ($clone, $merge) = $ATTRIBUTES{$name}->@{qw(clone merge)};
  die "Scope attribute $name: unknown clone $clone\n"
    if $clone ne 'none' && !$CLONE{$clone};
  die "Scope attribute $name: unknown merge $merge\n"
    if !ref $merge && $merge ne 'none' && !$MERGE{$merge};
}

my $Global_scope;
_reset();

sub get_global_scope ($class) { return $Global_scope }

sub get_isolation_scope ($class) {
  return Sentry::Scope::Context->active->isolation;
}

sub get_current_scope ($class) {
  return Sentry::Scope::Context->active->current;
}

# Never undef: callers need no check, and capturing without client costs
# nothing
sub get_client ($class) {
  state $no_op = Sentry::Client::NoOp->new;
  my $context = Sentry::Scope::Context->active;
  return $context->current->client // $context->isolation->client
    // $Global_scope->client // $no_op;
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

# Like other SDKs, clones the current scope as well: data of the current
# scope must not leak out of the isolated unit of work either
sub with_isolation_scope ($class, $cb) {
  my $context = Sentry::Scope::Context->active->clone;
  return Sentry::Scope::Context->run($context, $cb, $context->isolation);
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
sub _reset ($class = __PACKAGE__) {
  $Global_scope = Sentry::Scope->new;
  Sentry::Scope::Context->replace(Sentry::Scope::Context->new(
    isolation =>
      Sentry::Scope->new(_trace_owner => Sentry::Internal::Process->id),
    current => Sentry::Scope->new
  ));
  return;
}

# For Sentry::Test, which restores the global scope after a case. Returns
# the one before.
sub _set_global_scope ($class, $scope) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  my $previous = $Global_scope;
  $Global_scope = $scope;
  return $previous;
}

sub set_client ($self, $client) {
  $self->client($client);
  return $self;
}

sub set_span ($self, $span) {
  $self->span($span);
  return $self;
}

sub set_user ($self, $user) {
  $self->user($user);
  $self->session->set_user($user) if $self->session;
  return $self;
}

sub set_extra ($self, $name, $value) {
  $self->extra->{$name} = $value;
  return $self;
}

sub set_extras ($self, $extras) {
  $self->extra({ $self->extra->%*, $extras->%* });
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
  $self->tags({ $self->tags->%*, $tags->%* });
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
  $self->level($level);
  return $self;
}

# The name is the root span's: renaming only what events of this scope get
# would leave the span tree, and the source Sentry groups it by, behind.
# Integrations keep a name with source custom.
sub set_transaction_name ($self, $name, $source = 'custom') {
  $self->transaction_name($name)
    ->transaction_source(defined $name ? $source : undef);
  my $root = defined $name && $self->_root_span;
  $root->set_name($name, $source) if $root;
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
  $self->fingerprint($fingerprint);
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
  $self->attachments([]);
  return $self;
}

# Keeps the event processors, like other Sentry SDKs: they are set up by
# integrations, not by the application
sub clear ($self) {
  for my $name (sort keys %ATTRIBUTES) {
    my $clear = $ATTRIBUTES{$name}{clear};
    if (ref $clear) {
      $self->$clear;
    } elsif ($clear) {
      delete $self->{$name};
    }
  }
  return $self;
}

# When each breadcrumb was added, across the scopes: they are merged in
# that order, never by timestamp, as the spec says. Keyed by the
# breadcrumb, which copies of a scope share; gone with it.
fieldhash my %Added;
my $Breadcrumbs_added = 0;

# Breadcrumbs added directly to a scope (e.g. in configure_scope) get the
# same treatment as those of Sentry::SDK->add_breadcrumb: before_breadcrumb
# may have to scrub personal data. None while the SDK is disabled, as the
# spec says.
sub add_breadcrumb ($self, $breadcrumb, $hint = undef) {
  my $client = $self->client // Sentry::Scope->get_client;
  return $self if !$client->is_active;
  my $options = $client->get_options;
  $breadcrumb
    = { timestamp => Sentry::Internal::Clock::now(), $breadcrumb->%* };

  if (my $before_breadcrumb = $options->{before_breadcrumb}) {
    $breadcrumb = try_catch(
      sub { $before_breadcrumb->($breadcrumb, $hint // {}) },
      sub ($error) {
        logger->error(
          "before_breadcrumb failed, dropping the breadcrumb: $error");
        return undef;
      }
    );
    return $self unless $breadcrumb;
  }

  my $breadcrumbs = $self->breadcrumbs;
  push $breadcrumbs->@*, $breadcrumb;
  $Added{$breadcrumb} = ++$Breadcrumbs_added;

  my $max_breadcrumbs = $options->{max_breadcrumbs};
  splice $breadcrumbs->@*, 0, $breadcrumbs->@* - $max_breadcrumbs
    if $breadcrumbs->@* > $max_breadcrumbs;

  return $self;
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
  $self->breadcrumbs([]);
  $self->_hidden_breadcrumbs({
    map { (refaddr $_ => $_) }
      map { $_->breadcrumbs->@* } grep { $_ != $self } $Global_scope,
    Sentry::Scope->get_isolation_scope
  });
  return $self;
}

# The trace of a unit of work (e.g. a request), see
# Sentry::Internal::Tracing::PropagationContext. Read from the isolation scope;
# integrations call continue_trace or set_new_propagation_context where a
# new unit of work begins. A forked child (e.g. a prefork worker) is a unit
# of work of its own: outside of requests, its events must not join the
# trace of its parent and siblings. A trace the parent continued (e.g. from
# SENTRY_TRACE) goes on in the child.
sub propagation_context ($self, @value) {
  if (@value) {
    $self->{propagation_context} = $value[0];
    $self->_trace_owner(Sentry::Internal::Process->id)
      if defined $self->_trace_owner;
    return $self;
  }

  my $context = $self->{propagation_context};
  my $owner   = $self->_trace_owner;
  if (defined $owner && !Sentry::Internal::Process->owns($owner)) {
    $self->_trace_owner(Sentry::Internal::Process->id);
    undef $context if $context && !$context->is_continued;
  }
  return $self->{propagation_context} = $context
    // Sentry::Internal::Tracing::PropagationContext->new;
}

sub set_new_propagation_context ($self) {
  $self->propagation_context(
    Sentry::Internal::Tracing::PropagationContext->new);
  return $self;
}

# Continues the trace of incoming sentry-trace and baggage headers, or
# starts a new one if there is none (or none to continue). Header names
# are case-insensitive and may be given as CGI variables (HTTP_BAGGAGE).
# Other variables of a CGI environment (e.g. SENTRY_TRACE) are no headers.
sub continue_trace ($self, $headers) {
  # Names differing in case only (or CGI's and HTTP's) give one list, in
  # the order of the names: never a choice by hash order
  my %incoming;
  for my $name (sort keys $headers->%*) {
    my $normalized = lc $name;
    $normalized =~ tr/_/-/ if $normalized =~ s/\Ahttp_//;
    next if $normalized ne 'sentry-trace' && $normalized ne 'baggage';
    my $value = $headers->{$name};
    push $incoming{$normalized}->@*,
      grep {defined} ref $value eq 'ARRAY' ? $value->@* : $value;
  }

  # A trace has one parent, but baggage may be split into several headers
  my $client = Sentry::Scope->get_client;
  $self->propagation_context(
    Sentry::Internal::Tracing::PropagationContext->from_incoming(
      sentry_trace   => ($incoming{'sentry-trace'} // [])->[0],
      baggage        => _joined($incoming{baggage}),
      org_id         => $client->org_id,
      strict         => $client->get_options->{strict_trace_continuation},
      trust_sampling => $client->get_options->{trust_incoming_sampling},
    ) // Sentry::Internal::Tracing::PropagationContext->new
  );
  return $self;
}

sub _joined ($values) {
  return $values && $values->@* ? join(',', $values->@*) : undef;
}

# What events and outgoing requests carry of the trace: the span while
# tracing is enabled, else the propagation context. As in sentry-python:
# the spans of disabled tracing would pass on a sampling decision nobody
# made.
sub _trace ($client, $span, $propagation_context) {
  return $span && $client->is_tracing_enabled ? $span : $propagation_context;
}

# The trace apply_to_event links events by, and the client
sub _event_trace ($self) {
  my $client = $self->client // Sentry::Scope->get_client;
  return (_trace($client, $self->span, $self->propagation_context), $client);
}

# The dynamic sampling context of that trace if it is the one of
# $trace_id, for the envelope header of an event linked by it. Compared
# by the trace, not by the context: one frozen from incoming baggage may
# lack the trace id.
sub dynamic_sampling_context_of ($self, $trace_id) {
  my ($trace, $client) = $self->_event_trace;
  return undef
    if !defined $trace_id || $trace->get_trace_context->{trace_id} ne $trace_id;
  return $trace->dynamic_sampling_context($client);
}

# The trace of the code running now, as trace_propagation tells it
sub trace_id ($class) {
  my $trace = _trace($class->get_client, $class->get_active_span,
    Sentry::Scope->get_isolation_scope->propagation_context);
  return $trace->get_trace_context->{trace_id};
}

# The ids logs and metrics are linked by: the trace, and the span if one
# is active
sub trace_ids ($self) {
  my $client = $self->client // Sentry::Scope->get_client;
  my $span   = $client->is_tracing_enabled ? $self->span : undef;
  my $trace  = $span // $self->propagation_context;
  return ("@{[ $trace->trace_id ]}",
    $span && $span->is_recording ? "@{[ $span->span_id ]}" : undef);
}

# The sentry-trace header and the dynamic sampling context for an
# outgoing request: of $span (e.g. the span of the request) or the active
# span, or of the propagation context of the isolation scope
sub trace_propagation ($class, $span = undef) {
  my $client = $class->get_client;
  my $trace  = _trace(
    $client,
    $span // $class->get_active_span,
    Sentry::Scope->get_isolation_scope->propagation_context
  );
  return ($trace->to_trace_parent, $trace->dynamic_sampling_context($client));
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

# Feedback is no event the user could refer to in feedback
sub capture_feedback ($self, $feedback, $hint = undef) {
  return $self->_capture(capture_feedback => $feedback, $hint);
}

# Logs and metrics with what they take of the scopes in effect
sub capture_log ($self, $log) {
  $self->_call_client(\&_telemetry_scope, capture_log => $log);
  return;
}

sub capture_metric ($self, $metric) {
  $self->_call_client(\&_telemetry_scope, capture_metric => $metric);
  return;
}

# A span that ended, with the data of the scopes in effect. Event
# processors never see it (see Sentry::Client->capture_span).
sub capture_span ($self, $span) {
  $self->_call_client(\&_span_scope, capture_span => $span);
  return;
}

# Returns what the client returns, i.e. the event id unless the event was
# dropped
sub _capture ($self, $method, @args) {
  return $self->_call_client(\&_merged, $method, @args);
}

# Calls the client with the scope $merge makes. Capturing must never break
# the application. Scalar context: a client returning an empty list (e.g. a
# mock) means no event id.
sub _call_client ($self, $merge, $method, @args) {
  my $client = Sentry::Scope->get_client;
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
  Sentry::Scope->get_isolation_scope->last_event_id($event_id)
    if defined $event_id;
  return $event_id;
}

# Pairs of sort key and breadcrumb. Breadcrumbs that were not added (e.g.
# given to new) stay behind their predecessor in the scope; without one,
# they come before the breadcrumbs of all scopes.
sub _ordered ($breadcrumbs) {
  my $added = 0;
  return map { [$added = $Added{$_} // $added, $_] } $breadcrumbs->@*;
}

# The data of the global, the isolation and this scope, in this order of
# precedence: the scope events are captured with
sub _merged ($self, $client) {
  return $self->_merged_attributes($client,
    grep { $ATTRIBUTES{$_}{merge} ne 'none' } keys %ATTRIBUTES);
}

# Logs may come by the thousand: only what they take of the scopes, the
# attributes, the trace, the user and the request (whose session cookie is
# scrubbed)
sub _telemetry_scope ($self, $client) {
  return $self->_merged_attributes($client,
    qw(attributes client propagation_context span user request));
}

# What spans take of the scopes: the root span all of them, see
# Sentry::Internal::Client::Spans
sub _span_scope ($self, $client) {
  return $self->_merged_attributes($client,
    qw(attributes client contexts request tags user));
}

# The name of the session cookie of the request being served, if its
# framework tells it; none otherwise
sub session_cookie ($self) {
  my $data = $self->request && $self->request->data;
  return $data ? grep {defined} $data->session_cookie : ();
}

sub _merged_attributes ($self, $client, @names) {
  my $isolation = Sentry::Scope->get_isolation_scope;
  my %context   = (
    scopes          => [_uniq_by_address($Global_scope, $isolation, $self)],
    client          => $client,
    options         => $client->get_options,
    isolation_scope => $isolation,
  );
  return Sentry::Scope->new(map { ($_ => _merger($_)->($_, \%context)) }
      @names);
}

sub _merger ($name) {
  my $merge = $ATTRIBUTES{$name}{merge};
  return ref $merge ? $merge : $MERGE{$merge};
}

# Combined in the order they were added
sub _merged_breadcrumbs ($, $context) {
  my $scopes = $context->{scopes};
  my %hidden = map { $_->_hidden_breadcrumbs->%* } $scopes->@*;
  my @breadcrumbs
    = map { $_->[1] }
    sort  { $a->[0] <=> $b->[0] }
    grep  { !$hidden{ refaddr $_->[1] } }
    map   { _ordered($_->breadcrumbs) } $scopes->@*;
  my $max_breadcrumbs = $context->{options}{max_breadcrumbs};
  splice @breadcrumbs, 0, @breadcrumbs - $max_breadcrumbs
    if @breadcrumbs > $max_breadcrumbs;
  return \@breadcrumbs;
}

sub _uniq_by_address (@scopes) {
  my %seen;
  return grep { !$seen{ refaddr $_ }++ } @scopes;
}

# https://develop.sentry.dev/sdk/telemetry/spans/#starting-spans
# A child of parent_span if given, of the active span if not, a root span
# if there is none (or parent_span is undef). A root span joins the trace
# its isolation scope continues (e.g. of an incoming request), or the one
# given by an integration; others start a trace of their own: a process
# starting one per job must not put all into one trace. Spans matching
# ignore_spans and those of traces not sampled are not recorded.
sub start_span ($self, $options) {
  my %options = $options->%*;
  my $client  = Sentry::Scope->get_client;
  my $parent
    = exists $options{parent_span} ? delete $options{parent_span} : $self->span
    // Sentry::Scope->get_active_span;
  my $active     = delete $options{active} // !!1;
  my $links      = delete $options{links}  // [];
  my $name       = delete $options{name}   // '';
  my $attributes = { (delete $options{attributes} // {})->%* };
  my %internal = map { exists $options{$_} ? ($_ => delete $options{$_}) : () }
    qw(propagation_context sampling_context);
  logger->warn("start_span ignores unknown options: @{[ sort keys %options ]}")
    if %options;

  # A span ignored stands in for its parent
  $parent = $parent->parent
    while $parent && $parent->can('parent') && $parent->parent;

  my $span
    = $parent
    ? _child_span($client, $parent, $name, $attributes)
    : $self->_new_root_span($client, $name, $attributes, %internal);
  $span->set_attributes($attributes)->add_links($links) if $span->is_recording;
  return $span->_start_in(Sentry::Scope->get_isolation_scope, $self, $active);
}

sub _child_span ($client, $parent, $name, $attributes) {
  my $root = $parent->root_span;
  return Sentry::Tracing::NoopSpan->new(_root => $root, reason => $root->reason)
    if !$parent->is_recording;
  return Sentry::Tracing::NoopSpan->new(
    parent => $parent,
    reason => Sentry::Internal::Transport::ClientReports::IGNORED
  ) if $root->is_ignored || _is_ignored($client, $name, $attributes);
  return Sentry::Tracing::Span->new(
    trace_id       => $parent->trace_id,
    parent_span_id => $parent->span_id,
    _root          => $root,
    name           => $name,
  );
}

# %internal: propagation_context (the trace of an integration's unit of
# work) and sampling_context (for traces_sampler)
sub _new_root_span ($self, $client, $name, $attributes, %internal) {
  $client->before_start_root_span;
  my $propagation = $internal{propagation_context};
  my $isolation   = Sentry::Scope->get_isolation_scope;
  $propagation //= $isolation->propagation_context
    if $isolation->propagation_context->is_continued;
  $propagation //= Sentry::Internal::Tracing::PropagationContext->new;
  $attributes->{'sentry.segment.name.source'} //= 'custom';

  my $options = $client->get_options;
  if (_is_ignored($client, $name, $attributes)) {
    # Its trace is not recorded here: callees should not record it either
    return Sentry::Tracing::NoopSpan->new(
      propagation_context => $propagation,
      name                => $name,
      Sentry::Options->is_tracing_enabled($options)
      ? (
        reason => Sentry::Internal::Transport::ClientReports::IGNORED,
        propagated_sampled => !!0
        )
      : (),
    );
  }

  my %decision = decide_sampling(
    $options,
    name                => $name,
    attributes          => $attributes,
    propagation_context => $propagation,
    sampling_context    => $internal{sampling_context},
    downsample_factor   => $client->downsample_factor,
  );

  $propagation->adopt_sampling_decision(\%decision);

  my %root = (
    propagation_context => $propagation,
    trace_id            => $propagation->trace_id,
    parent_span_id      => $propagation->parent_span_id,
    sample_rate         => $decision{sample_rate},
    sampling_method     => $decision{sampling_method},
  );
  return Sentry::Tracing::Span->new(
    %root,
    name        => $name,
    name_source => $attributes->{'sentry.segment.name.source'}
  ) if $decision{sampled};
  return Sentry::Tracing::NoopSpan->new(
    %root,
    name               => $name,
    reason             => $decision{reason},
    propagated_sampled => defined $decision{reason} ? !!0 : undef,
  );
}

sub _is_ignored ($client, $name, $attributes) {
  my $patterns = $client->get_options->{ignore_spans};
  return
       $patterns
    && $patterns->@*
    && is_ignored_span($patterns, $name, $attributes);
}

# Events get the name of the root span (unless named already), renamed by
# set_transaction_name, or the one set without span, else the one a root
# span not recorded started with. The name of the scope may be stale: set
# on another scope than the one renaming the root span later.
sub _apply_transaction_name ($self, $event) {
  my $root = $self->span && $self->span->root_span;
  if ($root && $root->is_recording && length $root->get_name) {
    $event->{transaction} //= $root->get_name;
  } elsif (defined $self->transaction_name) {
    $event->{transaction} = $self->transaction_name;
  } elsif ($root && length $root->name) {
    $event->{transaction} //= $root->name;
  }
  return;
}

sub _root_request ($span) {
  my $root = $span->root_span;
  return $root && $root->request;
}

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

# Like sentry-python: the scope's values replace those of the event
sub _apply_feature_flags ($self, $event) {
  return if $self->feature_flags->is_empty;
  $event->{contexts}{flags} = {
    ($event->{contexts}{flags} // {})->%*,
    $self->feature_flags->to_context->%*,
  };
  return;
}

# The data of the scope; its processors are steps of the client's
# Sentry::Internal::Client::EventPipeline. In place: the client passes a copy.
sub apply_to_event ($self, $event) {
  merge($event, $self, 'extra')    if $self->extra;
  merge($event, $self, 'tags')     if $self->tags;
  merge($event, $self, 'user')     if $self->user;
  merge($event, $self, 'contexts') if $self->contexts;

  $self->_apply_feature_flags($event);

  $event->{level} = $self->level if $self->level;

  $self->_apply_transaction_name($event);

  # A request set on the root span by the application, else the one served
  my $request = $self->span && _root_request($self->span);
  $event->{request} //= $request if $request;
  $event->{request} //= $self->request->data->full
    if $self->request && $self->request->data;

  # Errors are linked by the trace of the scope: of the active span, or the
  # propagation context. A copy, which hooks may change.
  my $contexts = $event->{contexts} // {};
  my ($trace) = $self->_event_trace;
  $event->{contexts}
    = { trace => { $trace->get_trace_context->%* }, $contexts->%* }
    if !$contexts->{trace};

  $self->_apply_fingerprint($event);

  # Copies, so that before_send can't change the breadcrumbs of the scope
  $event->{breadcrumbs} = [
    ($event->{breadcrumbs} // [])->@*,
    map { +{ $_->%* } } $self->breadcrumbs->@*
  ];

  return $event;
}

# Copies the containers, not their content. A deep copy would also copy the
# span and the client, with its transport and user agent, on every clone.
sub clone ($self) {
  my %attributes;
  for my $name (keys %ATTRIBUTES) {
    my $copy = $CLONE{ $ATTRIBUTES{$name}{clone} } // next;
    $attributes{$name} = $copy->($self->$name);
  }
  return Sentry::Scope->new(%attributes);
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

The client of the current, else the isolation, else the global scope;
L<Sentry::Client::NoOp> if none has one.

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
    = Sentry::Scope->trace_propagation($span);

Internal, for HTTP client integrations (see
L<Sentry::Instrumentation::HttpClient/"propagate_trace">): the C<sentry-trace> value
and the dynamic sampling context of C<$span> or the active span while
tracing is enabled, else of the trace of the isolation scope.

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

Plain data accessors: C<attachments>, C<attributes> (a
C<Sentry::Internal::Scope::Attributes>), C<breadcrumbs>, C<client>, C<contexts>,
C<error_event_processors>, C<event_processors>, C<extra>,
C<feature_flags> (a L<Sentry::FeatureFlags>), C<fingerprint>,
C<last_event_id>, C<level>, C<propagation_context>, C<request>, C<session>
(of L<Sentry::SDK/"RELEASE HEALTH">), C<span>, C<tags>,
C<transaction_name>, C<transaction_source> (see L</set_transaction_name>)
and C<user>. They hold the data of this scope only; events get the data of
all scopes in effect. C<< Sentry::SDK->get_isolation_scope->transaction_source >>
tells whether the application named the request (C<custom>), also when its
root span is not recorded.

C<integration_data> holds what integrations keep for the unit of work, by
package; internal to them.

=head1 METHODS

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

=head2 propagation_context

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

Captures with this scope as current scope. L<Sentry::SDK/"capture_exception">
etc. call them on the current scope. The message is text or a
L<Sentry::LogEntry>.

=head2 capture_span

Internal: L<Sentry::Tracing::Span/"end"> calls it with the span ended, in
the scopes the span was started in, to send it with their release,
environment, user and request.

=head2 capture_log, capture_metric

  $scope->capture_log({ level => 'info', body => 'Order placed' });
  $scope->capture_metric({ type => 'counter', name => 'orders', value => 1 });

Capture a log or metric with the trace, span and user of the scopes in
effect, this one as current scope; see L<Sentry::Client/"capture_log"> for
the fields. L<Sentry::SDK/"logger"> and L<Sentry::SDK/"metrics"> call them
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

=head2 apply_to_event

  my $event = $scope->apply_to_event(\%event);

Applies the data of this scope to an event and returns it. Its event
processors run in the steps of C<Sentry::Internal::Client::EventPipeline>, as do
the error processors and the global event processors.

=head2 dynamic_sampling_context_of

  my $context = $scope->dynamic_sampling_context_of($trace_id);

The dynamic sampling context of the trace C<apply_to_event> links events
by, if it is the trace of C<$trace_id> (else C<undef>): the envelope of an
event linked by it carries it as header.

=head2 update

  $scope->update({ tags => { a => 1 }, level => 'warning' });

Applies a capture context (see L<Sentry::SDK/"capture_exception">).

=head1 FUNCTIONS

=head2 add_global_event_processor, get_global_event_processors

  Sentry::Scope::add_global_event_processor(sub ($event, $hint) { ...; $event });

Event processors for the events of all scopes and clients. The SDK's
integrations add none: they process the events of the clients using them
with L<Sentry::Integration::Base/"process_event">, which runs before the
global event processors.

=cut
