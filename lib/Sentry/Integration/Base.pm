package Sentry::Integration::Base;
use Sentry::Base -base;

use Sentry::DataScrubber         ();
use Sentry::Guard                ();
use Sentry::Integration::Patcher ();
use Sentry::Logger               qw(logger);
use List::Util                   qw(first);
use Sentry::Scope                ();
use Sentry::Stacktrace           ();
use Sentry::Tracing::Baggage     qw(with_sentry_entries);
use Sentry::Try                  qw(try_catch);
use Sentry::Util                 qw(is_sdk_io);

# Its wrappers sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

# Likewise for DBIx::Class, which reports its exceptions at the first frame
# outside of its packages and of those such a frame's package names here
# (see DBIx::Class::Carp)
sub _skip_namespace_frames ($class) {'^Sentry::'}    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)

has breadcrumbs => 1;
has tracing     => 1;

sub name ($self) { ref $self || $self }

# A misspelt argument would silently do nothing. Integrations are created
# by the application's call of init, so this dies there, not in production
# traffic. Also for those of the application.
Sentry::Base::unknown_arguments(__PACKAGE__, 'die');

# Its attributes, not its methods: name or setup are no options
sub arguments ($class) {
  return Sentry::Base::attributes($class);
}

sub _arguments ($class) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  return $class->arguments;
}

# The origin of the integration's spans, auto.<category>.<name> as in the
# official SDKs (e.g. auto.db.dbi)
sub origin ($self) {
  return 'auto';
}

# Called at every init for the client that uses the integration, after
# setup_once: for what belongs to a client rather than to the process
sub setup ($self, $client) {
  return;
}

# Why the SDK has no DSN, if this integration knows (e.g. that the server
# hides the environment): init then warns with it
sub missing_dsn_hint ($self) {
  return undef;
}

# Integrations patch process-wide code once. Whether and how a patched call
# is recorded is decided per call by the integration instance of the current
# client (see `patch`), so later inits with other options take effect.
sub setup_once ($self) {
  $self->install;
  return;
}

# Like sentry-javascript's processEvent: called by the client using the
# integration, unlike a global event processor, which every client runs
sub process_event ($self, $event, $hint, $client) {
  return $event;
}

sub process_span ($self, $span, $client) {
  return;
}

sub install ($self) {
  die ref($self) . ' must implement install() or setup_once()';
}

# Integrations whose preconditions failed, with the reason: their wrappers
# call the original code only
my %Disabled;

# Integrations that instrumented something in this process, e.g. once the
# module they patch was loaded
my %Active;

# Wraps $package::$method as soon as $module is loaded, if the module
# provides what the integration relies on (see `incompatibility`). The
# wrapper is only called while the current client has this integration
# enabled:
#   $wrapper->($integration, $orig, @args)
# %options go to Sentry::Integration::Patcher::around.
sub patch ($self, $module, $package, $method, $wrapper, %options) {
  my $class = ref $self;

  # The wrapper is code of the integration: carp and croak of the wrapped
  # code (e.g. DBI->connect) name the application, as without the SDK
  Sentry::Base::hide_from_carp($class);

  Sentry::Integration::Patcher::when_loaded(
    $module => sub {
      return if $Disabled{$class};

      my $problem = $self->incompatibility($module)
        // missing_api([$package, $method]);
      return $self->disable($problem) if defined $problem;

      Sentry::Integration::Patcher::around(
        $package, $method,
        # Without signature: the arguments stay aliased to the caller's
        # variables, which some functions assign to (e.g. IPC::Open3's
        # handles)
        sub {
          my $orig = shift;
          my $integration
            = !$Disabled{$class}
            && !is_sdk_io()
            && ${^GLOBAL_PHASE} ne 'DESTRUCT'
            && Sentry::Scope->get_client->get_integration($class)
            or return $orig->(@_);

          # What the wrapper does first must not change the $! and $? the
          # original sees
          my ($errno, $child_error) = (0+ $!, $?);
          my $call_orig = sub {
            ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
            goto &$orig;
          };
          return $wrapper->($integration, $call_orig, @_);
        },
        $class,
        %options
      );
      $self->activate;
    }
  );

  return;
}

# Why the integration cannot work with the loaded $module, if it can't.
# Integrations relying on more than the patched method (private methods,
# internals of other classes) check it here.
sub incompatibility ($self, $module) {
  return undef;
}

# Turns the integration off for the process, the application keeps running
sub disable ($self, $reason) {
  my $class = ref $self || $self;
  return if $Disabled{$class};

  chomp $reason;
  $Disabled{$class} = $reason;
  logger->warn("$class disabled: $reason");
  return;
}

sub is_disabled ($self) {
  return !!$Disabled{ ref $self || $self };
}

# For integrations instrumenting without `patch`: call it once they have
# instrumented something
sub activate ($self) {
  $Active{ ref $self || $self } = 1;
  return;
}

# Whether the integration instruments anything in this process, as sent
# in sdk.integrations
sub is_active ($self) {
  return !!$Active{ ref $self || $self } && !$self->is_disabled;
}

# For tests
sub _reset_disabled ($package) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  %Disabled = ();
  return;
}

# A description of the methods missing of [$class, @methods], if any
sub missing_api (@api) {
  my @missing;
  for my $class_methods (@api) {
    my ($class, @methods) = $class_methods->@*;
    push @missing, map {"${class}::$_"} grep { !$class->can($_) } @methods;
  }
  return @missing ? "missing @missing" : undef;
}

# Calls $code in the caller's context, inside a child span of the current
# span if tracing is enabled. The span is finished in any case, with status
# internal_error if $code dies; the exception passes unchanged.
# $on_finish->($span, $error, @result) records breadcrumbs and response data.
# Failures of the SDK are logged and never reach the application.
sub in_span ($self, $span_context, $code, $on_finish = undef) {
  my $parent = guarded(sub { Sentry::Scope->get_active_span });
  return $self->in_child_span($parent, $span_context, $code, $on_finish);
}

# Like in_span, with the span active while $code runs: spans and errors of
# what it calls (e.g. the requests of a transport, nested templates) belong
# to it
sub in_active_span ($self, $span_context, $code, $on_finish = undef) {
  my $in_span = sub ($scope = undef) {
    return $self->in_span(
      $span_context,
      sub ($span) {
        $scope->set_span($span) if $scope && $span;
        return $code->($span);
      },
      $on_finish
    );
  };

  # A scope of its own is only needed if there will be a span
  return $self->tracing && guarded(sub { Sentry::Scope->get_active_span })
    ? Sentry::Scope->with_scope($in_span)
    : $in_span->();
}

# Like in_span, with the span a child of $parent (if any) instead of the
# current span, e.g. to nest spans of one call
sub in_child_span ($self, $parent, $span_context, $code, $on_finish = undef) {
  my $span = $parent && guarded(sub {
    return unless $self->tracing;
    return $self->start_child_span($parent, $span_context);
  });

  # Finishes the span while perl unwinds, without catching the exception:
  # a rethrow would call the application's die handler once more
  my $guard = ($span || $on_finish)
    && Sentry::Guard->new(\&_unwound, $span, $on_finish);

  my $want = wantarray;
  my @result;
  if    ($want)         { @result = $code->($span) }
  elsif (defined $want) { $result[0] = $code->($span) }
  else                  { $code->($span) }
  return $want ? @result : $result[0] if !$guard;
  $guard->dismiss;

  # What the code left in $! and $? (e.g. a failed connect, the status of a
  # command) is what the application checks, not what the SDK leaves
  my ($errno, $child_error) = (0+ $!, $?);
  _finish($span, $on_finish, !!0, undef, @result);
  ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return $want ? @result : $result[0];
}

# A span of $parent, not active: { op, description, data, origin } as the
# integrations describe their calls become name and attributes
sub start_child_span ($self, $parent, $span_context) {
  my %attributes = (
    ($span_context->{data} // {})->%*,
    'sentry.origin' => $span_context->{origin} // $self->origin,
    defined $span_context->{op} ? ('sentry.op' => $span_context->{op}) : (),
  );
  return Sentry::Scope->get_current_scope->start_span({
    name        => $span_context->{description} // $span_context->{op} // '',
    parent_span => $parent,
    active      => !!0,
    attributes  => \%attributes,
  });
}

sub _unwound ($failed, $error, $span, $on_finish) {
  return _finish($span, $on_finish, $failed, $error);
}

sub _finish ($span, $on_finish, $failed, $error, @result) {
  guarded(sub { $on_finish->($span, $error, @result) }) if $on_finish;
  guarded(sub {
    $span->set_status('error') if $failed && !$span->has_status;
    $span->end;
  }) if $span;
  return;
}

use constant _MS_PER_SECOND => 1000;

# Like sentry-python's enable_db_query_source: a slow query names the code
# of the application that ran it, which Sentry's Queries insight shows.
# Called before the span finishes, inside the call of the application.
sub add_query_source ($self, $span) {
  return if !$span;
  my $client  = Sentry::Scope->get_client;
  my $options = $client->get_options;
  return
    if !$options->{enable_db_query_source}
    || $span->elapsed * _MS_PER_SECOND
    <= ($options->{db_query_source_threshold_ms} // 0);

  my $stacktrace = Sentry::Stacktrace->from_caller($client->stacktrace_options,
    include_source_context => 0);
  my $frame = first { $_->in_app } reverse $stacktrace->frames->@* or return;

  my %source = (
    'code.filepath'  => $frame->filename,
    'code.lineno'    => $frame->line,
    'code.function'  => $frame->function,
    'code.namespace' => $frame->module,
  );
  $span->set_attribute($_ => $source{$_})
    for grep { defined $source{$_} } sort keys %source;
  return;
}

# Adds the trace headers for $url to an outgoing request: $header->($name)
# returns a header, $header->($name, $value) sets it, like the header
# methods of HTTP::Headers and Mojo::Headers. $span is the span of the
# request, if any.
sub propagate_trace ($self, $span, $url, $header) {
  guarded(sub {
    return if !Sentry::Scope->get_client->should_propagate_trace($url);

    my ($trace_parent, $sampling_context)
      = Sentry::Scope->trace_propagation($span);
    $header->('sentry-trace' => $trace_parent);
    $header->(baggage =>
        with_sentry_entries(scalar $header->('baggage'), $sampling_context));
  });
  return;
}

# What a client library sending its requests over HTTP (e.g. GraphQL::Client)
# knows about the request it is sending, for the HTTP client integration
# recording it (see with_http_request_details)
our $Http_request_details;    ## no critic (Variables::ProhibitPackageVars)

sub with_http_request_details ($self, $details, $code) {
  local $Http_request_details = $details;    ## no critic (Variables::ProhibitLocalVars)
  return $code->();
}

# The span and breadcrumb data of an outgoing HTTP request, as sentry-python
# records them: the query apart from the URL, both without credentials
sub http_request_data ($self, $method, $url) {
  my $details = $Http_request_details // {};
  my ($bare_url, $query)
    = Sentry::DataScrubber->from_current_client(
      ($details->{sensitive_query_parameters} // [])->@*)->url_and_query($url);
  return {
    url                   => $bare_url,
    'http.request.method' => $method,
    defined $query && length $query ? ('http.query' => $query) : (),
    ($details->{data} // {})->%*,
  };
}

# The context of the span of an outgoing HTTP request, its data that of the
# breadcrumb, too
sub http_client_span_context ($self, $method, $url) {
  my $data      = $self->http_request_data($method, $url);
  my $operation = ($Http_request_details // {})->{operation};
  return {
    op          => 'http.client',
    description => "$method $data->{url}"
      . (defined $operation ? " ($operation)" : ''),
    data => $data,
  };
}

# The size of the response body, from its Content-Length, as the JavaScript
# SDK records it on http.client spans
sub set_response_length ($self, $span, $length) {
  $span->set_attribute('http.response_content_length' => 0+ $length)
    if $span && defined $length && $length =~ /\A[0-9]+\z/;
  return;
}

# Breadcrumbs belong to the unit of work (e.g. the request), like those of
# Sentry::SDK->add_breadcrumb
sub add_breadcrumb ($self, $breadcrumb, $hint = undef) {
  Sentry::Scope->get_isolation_scope->add_breadcrumb($breadcrumb, $hint);
  return;
}

# Runs SDK code on behalf of the application: an error is logged, not thrown
sub guarded ($code) {
  return try_catch(
    $code,
    sub ($error) {
      logger->error("Integration failed: $error");
      return undef;
    }
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Base - Base class for integrations

=head1 SYNOPSIS

  package My::Integration::Foo;
  use parent 'Sentry::Integration::Base';
  use feature 'signatures';

  sub install ($self) {
    $self->patch(
      'Foo', 'Foo', 'fetch',
      sub ($integration, $orig, $foo, $key) {
        return $integration->in_span(
          { op => 'cache.get', description => $key },
          sub ($span) { $orig->($foo, $key) },
          sub ($span, $error, @result) {
            $integration->add_breadcrumb({ category => 'cache', message => $key })
              if $integration->breadcrumbs;
          },
        );
      }
    );
  }

  # Enable or configure it
  Sentry::SDK->init({ integrations => [My::Integration::Foo->new] });

=head1 DESCRIPTION

Integrations instrument third-party code by wrapping its methods. The
wrappers are installed once per process and integration class, as soon as
the instrumented module is loaded. Every call then asks the current client
for its instance of the integration: without one (no client, or the
integration is not enabled) the original method runs untouched, otherwise
the wrapper runs with that instance, so the options of the latest
L<Sentry::SDK/"init"> apply. To add to or drop the events of the clients
using it, an integration overrides L</"process_event">.

Code of the SDK must never change what the application does: errors in a
wrapper are logged, exceptions of the original method pass through
unchanged, and the calling context (list, scalar, void) is kept, as are
C<$!> and C<$?>. Integrations leave the SDK's own requests to Sentry alone.

What an integration knows about the code it instruments goes into the
registries of the SDK when its module is loaded, also when the integration
is not enabled: that describes code, it does not instrument it. The
registries are internal, for the SDK's own integrations, and may change.

=over

=item *

L<Sentry::Exception/"register_adapter">: type, value, stack frames and
cause of the exception classes of the instrumented library (e.g. the type
of a L<Template::Exception>).

=item *

L<Sentry::Stacktrace/"register_frame_filter">: code whose frames are noise
in stack traces, e.g. the SDK's plugins outside the namespace C<Sentry::>.

=item *

L<Sentry::AtExit/"register">: what is left to do when the process exits
(e.g. the request of a CGI script), in a fixed order.

=back

=head1 ATTRIBUTES

=head2 breadcrumbs

Record breadcrumbs. Default: 1.

=head2 tracing

Record spans. Default: 1.

=head1 METHODS

=head2 install

  sub install ($self) { ... }

Override to install the wrappers, usually with L</"patch">. Called once per
process and integration class.

=head2 setup_once

  sub setup_once ($self) { ... }

Called by the SDK once per process and integration class. Integrations
that do not use L</"patch"> may override it instead of L</"install">; they
are then responsible for checking whether they are enabled.

=head2 process_event

  sub process_event ($self, $event, $hint, $client) {
    $event->{tags}{queue} = current_queue() // return $event;
    return $event;
  }

Override to add to or drop the events of the clients using the integration,
like sentry-javascript's C<processEvent>. Returns the event, changed or
not, or C<undef> to drop it. If the integration dies or returns no event,
the event is dropped with an error in the log naming the integration
(client report reason C<callback_error>), like event processors (see
L<Sentry::Scope/"add_event_processor">).
Called for every event (errors, messages, feedback) of a client whose L<integrations|Sentry::SDK/"integrations">
include this one, with the client capturing it. Clients without the
integration, e.g. one created for tests, never call it.

The events pass, in this order (the processors of the scopes first, then
the global ones, as the
L<spec|https://develop.sentry.dev/sdk/foundations/client/#event-pipeline>
says):

=over

=item 1.

the error processors of the scopes (L<Sentry::Scope/"add_error_processor">,
only events with an exception),

=item 2.

the event processors of the global, isolation and current scope
(L<Sentry::Scope/"add_event_processor">), in that order,

=item 3.

C<process_event> of the client's integrations, in the order of the
integrations: the default ones (one of the option
L<Sentry::SDK/"integrations"> of the same class takes its place), the other
ones of that option as given, then the one of
L<Sentry::SDK/"functions_to_trace">,

=item 4.

the global event processors (L<Sentry::Scope/"add_global_event_processor">),

=back

then L<Sentry::SDK/"ignore_errors">, L<Sentry::SDK/"before_send"> and its
siblings (see L<Sentry::Client::EventPipeline> for all steps). Events captured without
a scope (calling the client's methods directly) only pass C<process_event>.

Spans are no events: they pass L</process_span> instead.

=head2 process_span

  sub process_span ($self, $span, $client) {
    $span->{attributes}{'messaging.destination.name'} //= current_queue()
      if $span->{is_segment};
  }

Override to add to the spans of the clients using the integration, like
the C<processSpan> hooks of sentry-javascript, see
L<the spec|https://develop.sentry.dev/sdk/telemetry/spans/#replacing-event-processors>.
C<$span> is the span as it will be sent, a hash of C<name>, C<trace_id>,
C<span_id>, C<parent_span_id>, C<status>, C<is_segment> (true for the root
span, which carries the request, tags and contexts), C<start_timestamp>,
C<end_timestamp>, C<attributes> (plain values) and C<links>; change it in
place, the return value is ignored. Called for every span that ended,
after the attributes of the client and the scopes are set and before the
attributes are scrubbed and passed to L<Sentry::SDK/"before_send_span">.
A span cannot be dropped: an integration not wanting some spans does not
start them. If it dies, the span is sent as the integration left it, with
an error in the log naming the integration.

=head2 new

  my $integration = My::Integration::Foo->new(breadcrumbs => 0);

Dies on arguments that are not among L</"arguments">, so that a misspelt
one does not silently do nothing.

=head2 arguments

  sub arguments ($class) { ($class->SUPER::arguments, qw(ttl prefix)) }

The names of the arguments L</"new"> takes: by default the attributes of
the SDK's integrations (L</"breadcrumbs">, L</"tracing"> and those of the
integration class). An integration of its own with arguments of its own
overrides it to add them.

=head2 setup

  sub setup ($self, $client) { ... }

Override for what belongs to a client rather than to the process: called
for every client using the integration, after L</"setup_once">: at each
L<Sentry::SDK/"init">, or for a default integration once the application
loads a module it instruments, which may be during a request.

=head2 missing_dsn_hint

  sub missing_dsn_hint ($self) {
    return under_my_server() ? 'pass SENTRY_DSN with ...' : undef;
  }

Override if the integration knows why the SDK may have no DSN, e.g. a
server that hides the environment variables: L<Sentry::SDK/"init"> without
DSN then warns with the returned text (once per process).

=head2 origin

  sub origin ($self) { 'auto.db.foo' }

The origin of the integration's spans (see
L<trace origin|https://develop.sentry.dev/sdk/telemetry/traces/trace-origin/>):
C<auto.E<lt>categoryE<gt>.E<lt>nameE<gt>>. L</"in_span"> sets it. Default:
C<auto>.

=head2 name

The name of the integration, its class name.

=head2 patch

  $self->patch($module, $package, $method, sub ($integration, $orig, @args) { ... });

Wraps C<$package::$method> once C<$module> is loaded, whether that happens
before or after C<init>. The module is never loaded by the SDK. If the
method is missing or L</"incompatibility"> reports a problem, the
integration is disabled instead. The arguments after C<$orig> are aliased
to the caller's variables, as in C<@_>; a wrapper of a function that
assigns to its arguments passes them on as C<@_[2 .. $#_]>.

  $self->patch($module, $package, $method, $wrapper, relocate_messages => 0);

Messages of C code (XS methods) that name the wrapper's line are changed to
name the caller's, as without the SDK, at some cost per call. Hot XS methods
whose messages do not matter turn that off with C<relocate_messages =E<gt> 0>.

  $self->patch($module, $package, $function, $wrapper, imported => 1);

For functions the module exports: copies packages imported before the
wrapper was installed (e.g. before C<init>) are wrapped, too.

=head2 incompatibility

  sub incompatibility ($self, $module) {
    return missing_api(['Foo::Internal', qw(_fetch)]);
  }

Override to check what the integration relies on when C<$module> has been
loaded, beyond the patched method, which is always checked: return why it
cannot work, or undef. If it cannot, the integration is disabled with one
warning and the application runs as without it.

=head2 disable

  $integration->disable($reason);

Disables the integration for the process: its wrappers call the original
code only. Warns once.

=head2 is_disabled

Whether the integration has been disabled.

=head2 activate

  $integration->activate;

For integrations that instrument code without L</patch>: call it once the
integration instruments something in the process (e.g. a module it hooks
into was loaded). L</patch> does it itself.

=head2 is_active

Whether the integration instruments something in the process and is not
disabled. Only active integrations are listed in the C<sdk.integrations> of
events.

=head2 missing_api

  my $problem = Sentry::Integration::Base::missing_api(
    ['Foo', qw(fetch store)], ['Foo::Item', qw(key)]);

Describes the methods missing of the given classes, or returns undef.

=head2 in_span

  my @result = $integration->in_span(\%span_context, $code, $on_finish);

Calls C<< $code->($span) >> in the caller's context, inside a child span of
the current span if L</"tracing"> is enabled and a span is active (C<$span>
is undef otherwise). C<%span_context> describes the call as C<op>,
C<description> (the span's name), C<data> (attributes) and C<origin>
(default: L</"origin">), see L</"start_child_span">. The span ends in any
case, with status C<error> if C<$code> dies and no status was set. The
exception is not caught: the span ends while perl unwinds the stack, so
the application's C<$SIG{__DIE__}> runs once per C<die>, as without the
SDK. C<< $on_finish->($span, $error, @result) >> records breadcrumbs and
response attributes, before the span ends; failures in it are logged. C<$error> is the exception C<$code> died
with, if perl tells (it does not for one ending the program while the die
handler is disabled).

=head2 in_active_span

  my @result = $integration->in_active_span(\%span_context, $code,
    $on_finish);

Like L</"in_span">, but the span is the active one while C<$code> runs, in
a scope of its own: spans and errors of the code it calls belong to it.

=head2 in_child_span

  my @result = $integration->in_child_span($parent, \%span_context, $code,
    $on_finish);

Like L</"in_span">, but the span is a child of C<$parent> instead of the
current span; without C<$parent> there is no span. For nested spans of one
call, e.g. a C<cache.get> span around the C<db.redis> span of the command.

=head2 start_child_span

  my $span = $integration->start_child_span($parent,
    { op => 'db', description => $sql, data => \%attributes });

A span of C<$parent> (a L<Sentry::Tracing::Span>, or a
L<Sentry::Tracing::NoopSpan>), not active: named after C<description>
(else C<op>), with the attributes C<data>, C<sentry.op> (C<op>) and
C<sentry.origin> (C<origin>, default L</"origin">). For calls that do not
end where they start, e.g. requests answered in a callback; end it with
L<Sentry::Tracing::Span/"end">.

=head2 add_query_source

  $integration->in_span(\%span_context, $code, sub ($span, @) {
    $integration->add_query_source($span);
  });

For database integrations, like sentry-python's: if the query took longer
than L<Sentry::SDK/"enable_db_query_source, db_query_source_threshold_ms">, adds the innermost
frame of the application's code (see L<Sentry::SDK/"in_app_include, in_app_exclude">)
to the span, as C<code.filepath>, C<code.lineno>, C<code.function> and
C<code.namespace>. Call it from the code ending the span, while the
application's call is still on the stack.

=head2 propagate_trace

  $integration->propagate_trace($span, $url, sub { $request->header(@_) });

Adds the C<sentry-trace> and C<baggage> headers to an outgoing request if
C<$url> matches L<Sentry::SDK/"trace_propagation_targets">. The callback
returns the value of the header named by its first argument, or sets it to
the second argument, like the C<header> methods of L<HTTP::Headers> and
L<Mojo::Headers>. Entries of other vendors in an existing C<baggage> header
are kept. C<$span> is the span of the request, if any; without one, the
headers continue the active span or the trace of the isolation scope (see
L<Sentry::SDK/"get_traceparent, get_baggage">).

=head2 http_request_data

  my $data = $integration->http_request_data($method, $url);
  my $span_context = {
    op          => 'http.client',
    description => "$method $data->{url}",
    data        => $data,
  };

For HTTP client integrations: the data of an outgoing request for the
attributes of its span and the data of its breadcrumb, i.e. C<http.request.method>, C<url> without query, user info
and fragment, and the filtered query as C<http.query>, with the C<data> of
L</"with_http_request_details">.

=head2 http_client_span_context

  my $span_context = $integration->http_client_span_context($method, $url);
  my $data         = $span_context->{data};    # also for the breadcrumb

For HTTP client integrations: the context of the span (op C<http.client>)
of an outgoing request, with the L</"http_request_data"> as its data. It
is named after the method and the URL, followed by the C<operation> of
L</"with_http_request_details"> in parentheses, as the JavaScript SDK's
GraphQL client integration names spans: C<POST
https://api.example.com/graphql (query GetUser)>.

=head2 with_http_request_details

  my $result = $integration->with_http_request_details(
    {
      operation                  => 'query GetUser',
      data                       => { 'graphql.operation.name' => 'GetUser' },
      sensitive_query_parameters => ['variables'],
    },
    sub { $client->send_over_http(...) }
  );

For integrations of libraries that send their requests through an HTTP
client (e.g. L<Sentry::Integration::GraphQLClient>): calls the code in the
caller's context, and the HTTP client integrations add the details to the
spans and breadcrumbs of the requests it starts, see
L</"http_client_span_context">. The values of the
C<sensitive_query_parameters> in their URLs are filtered. The details apply
to the requests started while the code runs: also to those that callbacks
of an event loop it runs (e.g. a blocking Mojo::UserAgent request) start,
not to those started by callbacks after it returned.

=head2 set_response_length

  $integration->set_response_length($span, $content_length);

For HTTP client integrations: sets C<http.response_content_length> of the
span to the C<Content-Length> of the response, if it is a number of bytes.
Does nothing without span.

=head2 add_breadcrumb

  $integration->add_breadcrumb(\%breadcrumb, \%hint);

Adds a breadcrumb to the isolation scope, like
L<Sentry::SDK/"add_breadcrumb">.

=head2 guarded

  Sentry::Integration::Base::guarded(sub { ... });

Runs SDK code on behalf of the application: an error is logged, not thrown.

=cut
