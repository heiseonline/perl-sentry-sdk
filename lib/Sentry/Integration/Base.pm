package Sentry::Integration::Base;
use Mojo::Base -base, -signatures;

use Sentry::Integration::Patcher ();
use Sentry::Logger               qw(logger);
use Try::Tiny                    qw(catch try);

has breadcrumbs => 1;
has tracing     => 1;

has _get_current_hub => sub {
  sub { Sentry::Hub->get_current_hub }
};

sub name ($self) { ref $self || $self }

# Integrations patch process-wide code once. Whether and how a patched call
# is recorded is decided per call by the integration instance of the current
# client (see `patch`), so later inits with other options take effect.
sub setup_once ($self, $add_global_event_processor, $get_current_hub) {
  $self->_get_current_hub($get_current_hub);
  $self->install;
  return;
}

sub install ($self) {
  die ref($self) . ' must implement install() or setup_once()';
}

# Wraps $package::$method as soon as $module is loaded. The wrapper is only
# called while the current client has this integration enabled:
#   $wrapper->($integration, $hub, $orig, @args)
sub patch ($self, $module, $package, $method, $wrapper) {
  my $class           = ref $self;
  my $get_current_hub = $self->_get_current_hub;

  Sentry::Integration::Patcher::when_loaded(
    $module => sub {
      Sentry::Integration::Patcher::around(
        $package, $method,
        sub ($orig, @args) {
          my $hub = $get_current_hub->();
          my $integration
            = $hub && $hub->client && $hub->client->get_integration($class);

          return $orig->(@args) unless $integration;
          return $wrapper->($integration, $hub, $orig, @args);
        }
      );
    }
  );

  return;
}

# Calls $code in the caller's context, inside a child span of the current
# span if tracing is enabled. The span is finished in any case, with status
# internal_error if $code dies; the exception is rethrown unchanged.
# $on_finish->($span, $error, @result) records breadcrumbs and response data.
# Failures of the SDK are logged and never reach the application.
sub in_span ($self, $hub, $span_context, $code, $on_finish = undef) {
  my $want = wantarray;

  my $span = guarded(sub {
    return unless $self->tracing;
    my $parent = $hub->get_current_scope->get_span or return;
    return $parent->start_child($span_context);
  });

  # The eval must not change the $@ the code sees or leaves behind: callers
  # may inspect $@ of an earlier eval after an instrumented call
  my $errsv = $@;
  my @result;
  my $ok = eval {
    $@ = $errsv;    ## no critic (Variables::RequireLocalizedPunctuationVars)
    if    ($want)         { @result = $code->($span) }
    elsif (defined $want) { $result[0] = $code->($span) }
    else                  { $code->($span) }
    $errsv = $@;
    1;
  };
  my $error = $ok ? undef : $@;

  guarded(sub { $on_finish->($span, $error, @result) }) if $on_finish;
  guarded(sub {
    $span->status('internal_error') if defined $error && !$span->status;
    $span->finish;
  }) if $span;

  die $error unless $ok;
  $@ = $errsv;    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return $want ? @result : $result[0];
}

# Adds the trace headers for $url to an outgoing request via $set_headers
sub propagate_trace ($self, $hub, $span, $url, $set_headers) {
  return unless $span;
  guarded(sub {
    $set_headers->('sentry-trace' => $span->to_trace_parent)
      if $hub->should_propagate_trace($url);
  });
  return;
}

# Runs SDK code on behalf of the application: an error is logged, not thrown
sub guarded ($code) {
  return try {
    $code->();
  } catch {
    logger->error("Integration failed: $_");
    undef;
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Base - Base class for integrations

=head1 SYNOPSIS

  package My::Integration::Foo;
  use Mojo::Base 'Sentry::Integration::Base', -signatures;

  sub install ($self) {
    $self->patch(
      'Foo', 'Foo', 'fetch',
      sub ($integration, $hub, $orig, $foo, $key) {
        return $integration->in_span(
          $hub,
          { op => 'cache.get', description => $key },
          sub ($span) { $orig->($foo, $key) },
          sub ($span, $error, @result) {
            $hub->add_breadcrumb({ category => 'cache', message => $key })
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
L<Sentry::SDK/"init"> apply.

Code of the SDK must never change what the application does: errors in a
wrapper are logged, exceptions of the original method pass through
unchanged, and the calling context (list, scalar, void) is kept.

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

Called by the SDK. Integrations that do not use L</"patch"> may override it
instead of L</"install">; they are then responsible for checking whether
they are enabled.

=head2 name

The name of the integration, its class name.

=head2 patch

  $self->patch($module, $package, $method, sub ($integration, $hub, $orig, @args) { ... });

Wraps C<$package::$method> once C<$module> is loaded, whether that happens
before or after C<init>. The module is never loaded by the SDK.

=head2 in_span

  my @result = $integration->in_span($hub, \%span_context, $code, $on_finish);

Calls C<< $code->($span) >> in the caller's context, inside a child span of
the current span if L</"tracing"> is enabled and a span is active (C<$span>
is undef otherwise). The span is finished in any case, with status
C<internal_error> if C<$code> dies; the exception is rethrown.
C<< $on_finish->($span, $error, @result) >> records breadcrumbs and response
data; failures in it are logged.

=head2 propagate_trace

  $integration->propagate_trace($hub, $span, $url, sub (%headers) { ... });

Passes the tracing headers for an outgoing request to the callback if
C<$url> matches L<Sentry::SDK/"trace_propagation_targets">.

=head2 guarded

  Sentry::Integration::Base::guarded(sub { ... });

Runs SDK code on behalf of the application: an error is logged, not thrown.

=cut
