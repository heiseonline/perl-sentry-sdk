package Sentry::Integration::Base;
use Sentry::Internal::Base -base;

use Sentry::Instrumentation          ();
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::CallContext    ();
use Sentry::Internal::Logger         qw(logger);
use Sentry::Internal::Process        ();
use Sentry::Internal::SdkIo          qw(is_sdk_io);

# Its wrappers sit between the application and the code it calls: carp,
# croak and DBIx::Class report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);
Sentry::Internal::Base::hide_from_dbix_class_carp(__PACKAGE__);

has breadcrumbs => (default => !!1);
has tracing     => (default => !!1);

sub name ($self) { ref $self || $self }

# A misspelt argument would silently do nothing. Integrations are created
# by the application's call of init, so this dies there, not in production
# traffic. Also for those of the application.
Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'die');

# The origin of the integration's spans, auto.<category>.<name> (e.g.
# auto.db.dbi). Spec: telemetry/traces/trace-origin/
sub origin ($self) {
  return 'auto';
}

# All of them, for integrations with an origin per API or module
sub origins ($self) {
  return ($self->origin);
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

# Called by the client using the integration, unlike a global event
# processor, which every client runs
# Spec: foundations/client/integrations/#integration-interface
sub process_event ($self, $event, $hint, $client) {
  return $event;
}

sub process_span ($self, $span, $client) {
  return;
}

sub install ($self) {
  die ref($self) . ' must implement install() or setup_once()';
}

# The building block recording the integration's calls, see
# Sentry::Instrumentation: the family's (e.g. HTTP clients') or the generic
# one
sub instrumentation_class ($class) {'Sentry::Instrumentation'}

# For the call of $context: the options of the client making it apply,
# also to an integration two clients share. Without, for the call in effect.
sub instrumentation ($self, $context = Sentry::Internal::CallContext->current) {
  my $configured = $self->{_instrumentation} //= do {
    my $class = $self->instrumentation_class;
    require(($class =~ s{::}{/}gr) . '.pm');
    $class->new(
      origin      => $self->origin,
      tracing     => !!$self->tracing,
      breadcrumbs => !!$self->breadcrumbs,
    );
  };
  return $context->instrumentation($configured);
}

# Integrations whose preconditions failed, with the reason: their wrappers
# call the original code only
my %Disabled;

# Integrations that instrumented something in this process, e.g. once the
# module they patch was loaded
my %Active;

Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  __PACKAGE__,
  sub {
    %Disabled = ();
    %Active   = ();
  }
);

# Wraps $package::$method as soon as $module is loaded, if the module
# provides what the integration relies on (see `incompatibility`). The
# wrapper is only called while the current client has this integration
# enabled, with the context of the call (see Sentry::Internal::CallContext),
# resolved once:
#   $wrapper->($integration, $context, $orig, @args)
# %options go to Sentry::Instrumentation::Patcher::around.
sub patch ($self, $module, $package, $method, $wrapper, %options) {
  my $class = ref $self;

  # The wrapper is code of the integration: carp and croak of the wrapped
  # code (e.g. DBI->connect) name the application, as without the SDK
  Sentry::Internal::Base::hide_from_carp($class);

  Sentry::Instrumentation::Patcher::when_loaded(
    $module => sub {
      return if $Disabled{$class};

      my $problem = $self->incompatibility($module)
        // missing_api([$package, $method]);
      return $self->disable($problem) if defined $problem;

      Sentry::Instrumentation::Patcher::around(
        $package, $method,
        # Without signature: the arguments stay aliased to the caller's
        # variables, which some functions assign to (e.g. IPC::Open3's
        # handles)
        sub {
          my $orig = shift;
          my $context
            = !$Disabled{$class}
            && !is_sdk_io()
            && ${^GLOBAL_PHASE} ne 'DESTRUCT'
            && Sentry::Internal::CallContext->current;
          my $integration = $context && $context->integration($class)
            or return $orig->(@_);

          # What the wrapper does first must not change the $! and $? the
          # original sees
          my ($errno, $child_error) = (0+ $!, $?);
          my $call_orig = sub {
            ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
            goto &$orig;
          };
          return $wrapper->($integration, $context, $call_orig, @_);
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

# A description of the methods missing of [$class, @methods], if any
sub missing_api (@api) {
  my @missing;
  for my $class_methods (@api) {
    my ($class, @methods) = $class_methods->@*;
    push @missing, map {"${class}::$_"} grep { !$class->can($_) } @methods;
  }
  return @missing ? "missing @missing" : undef;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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
      sub ($integration, $context, $orig, $foo, $key) {
        my $instrumentation = $integration->instrumentation($context);
        return $instrumentation->in_span(
          { op => 'cache.get', description => $key },
          sub ($span) { $orig->($foo, $key) },
          sub ($span, $error, @result) {
            $instrumentation->add_breadcrumb(
              { category => 'cache', message => $key });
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

C<Sentry::Internal::Exception>: type, value, stack frames and
cause of the exception classes of the instrumented library (e.g. the type
of a L<Template::Exception>).

=item *

C<Sentry::Internal::Stacktrace>: code whose frames are noise
in stack traces, e.g. the SDK's plugins outside the namespace C<Sentry::>.

=item *

C<Sentry::Internal::AtExit>: what is left to do when the process exits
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
the C<processEvent> of the L<integration
interface|https://develop.sentry.dev/sdk/foundations/client/integrations/#integration-interface>.
Returns the event, changed or not, or C<undef> to drop it. If the
integration dies or returns no event, the event is dropped with an error in
the log naming the integration (client report reason C<callback_error>),
like event processors (see L<Sentry::Scope/"add_event_processor">). Called
for every event (errors, messages, feedback) of a client whose
L<integrations|Sentry::SDK/"integrations"> include this one, with the
client capturing it. Clients without the integration, e.g. one created for
tests, never call it.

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
siblings (see C<Sentry::Internal::Client::EventPipeline> for all steps). Events captured without
a scope (calling the client's methods directly) only pass C<process_event>.

Spans are no events: they pass L</process_span> instead.

=head2 process_span

  sub process_span ($self, $span, $client) {
    $span->{attributes}{'messaging.destination.name'} //= current_queue()
      if $span->{is_segment};
  }

Override to add to the spans of the clients using the integration, a span
processing hook as described in L<the
spec|https://develop.sentry.dev/sdk/telemetry/spans/#replacing-event-processors>.
C<$span> is the span as it will be sent, a hash of C<name>, C<trace_id>,
C<span_id>, C<parent_span_id>, C<status>, C<is_segment> (true for the root
span, which carries the request and contexts), C<start_timestamp>,
C<end_timestamp>, C<attributes> (plain values) and C<links>; change it in
place, the return value is ignored. Called for every span that ended, after
the attributes of the client and the scopes are set and before the span is
passed to L<Sentry::SDK/"before_send_span">. A span cannot be dropped: an
integration not wanting some spans does not start them. If it dies, the
span is sent as the integration left it, with an error in the log naming
the integration.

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
C<auto.E<lt>categoryE<gt>.E<lt>nameE<gt>>. L<Sentry::Instrumentation/"in_span"> sets it. Default:
C<auto>.

=head2 origins

  sub origins ($self) { ('auto.db.foo', 'auto.db.foo_xs') }

All origins of the integration's spans, for one that has several (e.g. one
per module it instruments), which passes the origin of each span to
L<Sentry::Instrumentation/"in_span">: its L</origin> is then only the
default. Default: L</origin>.

=head2 name

The name of the integration, its class name.

=head2 patch

  $self->patch($module, $package, $method,
    sub ($integration, $context, $orig, @args) { ... });

Wraps C<$package::$method> once C<$module> is loaded, whether that happens
before or after C<init>. The module is never loaded by the SDK. If the
method is missing or L</"incompatibility"> reports a problem, the
integration is disabled instead. C<$context> is what the call works with,
resolved once when it starts: pass it to L</instrumentation>, whose
L<Sentry::Instrumentation/"context"> tells its client and options. The
arguments after C<$orig> are aliased to the caller's variables, as in
C<@_>; a wrapper of a function that assigns to its arguments passes them
on as C<@_[3 .. $#_]>.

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

=head2 instrumentation

  $integration->instrumentation($context)->in_span(\%span_context, $code);

The building block recording the integration's calls: spans, breadcrumbs
and attributes, scrubbed when recorded (see L<Sentry::Instrumentation>),
with the integration's L</origin>, L</tracing> and L</breadcrumbs>, under
the options of the client making the call. In a wrapper of L</patch>, pass
its C<$context>; elsewhere (e.g. a listener the integration registers)
without, it is resolved for the call in effect.

=head2 instrumentation_class

  sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

The class of L</instrumentation>: L<Sentry::Instrumentation> by default,
the one of its family for an integration of HTTP clients
(L<Sentry::Instrumentation::HttpClient>) or databases
(L<Sentry::Instrumentation::Db>). L</instrumentation> loads it.

=cut
