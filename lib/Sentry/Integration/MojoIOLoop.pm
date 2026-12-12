package Sentry::Integration::MojoIOLoop;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation      qw(guarded);
use Sentry::Internal::SpanStatus ();

use List::Util                               qw(any);
use Scalar::Util                             qw(blessed refaddr);
use Sentry::Internal::AtExit                 ();
use Sentry::Integration::DieHandler          ();
use Sentry::Internal::Client::Cores          ();
use Sentry::Internal::Client::ExceptionEvent ();
use Sentry::Internal::Exception              ();
use Sentry::Internal::Guard                  ();
use Sentry::Internal::Stacktrace::Registry   ();
use Sentry::Internal::Transport::Protocol    ();
use Sentry::Instrumentation::Patcher         ();
use Sentry::Internal::CallContext            ();
use Sentry::Internal::Logger                 ();
use Sentry::Internal::Process                ();
use Sentry::Scope                            ();
use Sentry::Scope::Context                   ();

sub origin ($self) {'auto.function.mojo_ioloop'}

has async_context  => (default => 1);
has capture_errors => (default => 1);

use constant _MECHANISM_TYPE => 'auto.function.mojo_reactor';

# The methods registering callbacks: catch() calls then() in Mojolicious 8
# and 9, AWAIT_ON_READY resumes async subs (Future::AsyncAwait) since 9,
# where promises can be awaited.
# Exceptions of promise callbacks reject the next promise.
use constant _PROMISE_METHODS => qw(then finally AWAIT_ON_READY);

# The event loop runs these callbacks; their exceptions go to the reactor.
# Mojo::IOLoop's are class and instance methods. A non-blocking request
# calls back on the response.
use constant _LOOP_METHODS => (
  ['Mojo::IOLoop', qw(timer recurring next_tick)],
  ['Mojo::UserAgent', 'start']
);

# The exception of the last failed callback (or other code of ours, see
# note_failure), the scopes it ran in and the frames of its throw, until
# the reactor reports it. The reactor reports it right after the callback
# died, as a string; the original keeps objects and the request's scopes.
# If the exception is caught before it reaches the reactor, it stays until
# a callback of the loop starts or the next failure.
my $Failed_callback;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__, sub { undef $Failed_callback });

# The process forking a Mojo::IOLoop::Subprocess (see Sentry::Internal::Process->id),
# while it does so, and whether the child's callback runs. Set with local:
# the child never returns from the fork, so it keeps them.
## no critic (Variables::ProhibitPackageVars)
our $Forking;
our $In_child_callback = 0;
## use critic

# The child resets its loop before its callback starts. With Mojolicious
# before 9.0, that closes the connections it inherited, and callbacks of
# the parent's pending requests run in the child ("Premature connection
# close"): whatever they capture never happened in the parent and is
# dropped.
sub process_event ($self, $event, $hint, $client) {
  return $event
    if !defined $Forking
    || Sentry::Internal::Process->owns($Forking)
    || $In_child_callback;

  Sentry::Internal::Logger::logger->log(
    'Dropping an event of a subprocess captured before its callback started');
  return undef;
}

sub install ($self) {
  $self->_patch_all('Mojo::Promise', \&_with_bound_callbacks,
    [_PROMISE_METHODS]);

  # A promise settles through a next tick (or a timer) of its own, whose
  # callback only calls those registered with then etc., bound already
  $self->_patch_all(
    $_->[0],
    \&_with_bound_loop_callbacks,
    [$_->@[1 .. $_->$#*]],
    records => \&_is_not_from_promise
  ) for _LOOP_METHODS;

  # Private, but shared by run and run_p in Mojolicious 8 and 9
  $self->_patch_all('Mojo::IOLoop::Subprocess', \&_traced_subprocess,
    ['_start']);

  return;
}

# Promises can be awaited since Mojolicious 9: then AWAIT_ON_READY must be
# there, otherwise it need not
sub _patch_all ($self, $package, $wrapper, $methods, %options) {
  Sentry::Instrumentation::Patcher::when_loaded(
    $package => sub {
      $self->patch($package, $package, $_, $wrapper, %options)
        for grep { $_ ne 'AWAIT_ON_READY' || $package->can('AWAIT_GET') }
        $methods->@*;
    }
  );
  return;
}

# Called by the wrapper of the patched method: its caller is the caller of
# the method (see Sentry::Instrumentation::Patcher)
sub _is_not_from_promise (@) {
  return (caller 1)[0] ne 'Mojo::Promise';
}

# Methods used beyond the patched ones: errors of callbacks reach Sentry via
# the reactor's error event
use constant _USED_API => {
  'Mojo::IOLoop' => [
    ['Mojo::IOLoop',  qw(singleton reactor)],
    ['Mojo::Reactor', qw(on has_subscribers subscribers)],
  ],
  'Mojo::IOLoop::Subprocess' =>
    [['Mojo::IOLoop::Subprocess', qw(ioloop pid)]],
};

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    (_USED_API->{$module} // [])->@*);
}

sub _traced_subprocess ($integration, $context, $orig, $subprocess, $child,
  $parent) {
  local $Forking = Sentry::Internal::Process->id;    ## no critic (Variables::ProhibitLocalVars)
  return $orig->(
    $subprocess,
    _in_child(
      $child,
      Sentry::Scope->get_isolation_scope->propagation_context->fix_ids
    ),
    $integration->_bind_loop_callback(
      $subprocess->ioloop,
      _subprocess_span($integration->instrumentation($context), $parent)
    )
  );
}

sub _with_bound_callbacks ($integration, $context, $orig, $invocant, @args) {
  return $orig->($invocant, map { $integration->_bind($_) } @args);
}

sub _with_bound_loop_callbacks ($integration, $context, $orig, $invocant, @args)
{
  return $orig->($invocant, @args) if _is_request_to_sentry(@args);

  my $loop = $invocant->isa('Mojo::IOLoop') ? $invocant : 'Mojo::IOLoop';
  return $orig->(
    $invocant, map { $integration->_bind_loop_callback($loop, $_) } @args
  );
}

# The SDK's own requests (see Sentry::Internal::Transport::Delivery::Mojo),
# which carry its auth header: no scopes to carry, no errors to capture,
# and their callbacks must also run while it sends at exit
sub _is_request_to_sentry ($tx = undef, @) {
  return !!(
       blessed $tx
    && $tx->isa('Mojo::Transaction')
    && $tx->req->headers->header(
      Sentry::Internal::Transport::Protocol::AUTH_HEADER)
  );
}

# The callbacks of promises, which do not run after exit (see
# _bind_loop_callback): neither does the next tick settling a promise
sub _bind ($self, $cb) {
  return $cb if ref $cb ne 'CODE';
  my $unless_exiting = sub {
    return if Sentry::Internal::AtExit::is_exiting();
    return $cb->(@_);
  };
  return $self->async_context
    ? Sentry::Scope::Context->bind($unless_exiting)
    : $unless_exiting;
}

# The SDK runs the loop at exit to finish sending, after the application
# stopped it: callbacks of the application must not run then, they would
# find it torn down (e.g. the heartbeat of a stopped prefork worker). The
# timeouts Mojo::UserAgent sets for the SDK's requests do not run either:
# shutdown_timeout bounds the wait. One closure for that and the failure,
# inside the scopes: callbacks may be registered per request and more.
sub _bind_loop_callback ($self, $loop, $cb) {
  return $cb if ref $cb ne 'CODE';

  my $capture_errors = $self->capture_errors;
  _watch_errors($loop) if $capture_errors;

  # The loop ignores what its callbacks return
  my $callback = sub {
    return           if Sentry::Internal::AtExit::is_exiting();
    return $cb->(@_) if !$capture_errors;
    __PACKAGE__->forget_failure;
    my $guard = Sentry::Internal::Guard->new(\&_note_failure);
    $cb->(@_);
    $guard->dismiss;
    return;
  };
  return $self->async_context
    ? Sentry::Scope::Context->bind($callback)
    : $callback;
}

# While the reactor's eval unwinds the callback, in its scopes. Not over
# the one code further in noted with its own scopes, e.g. a failure of an
# exception page rendered in a timer.
sub _note_failure ($failed, $error) {
  __PACKAGE__->note_failure($error)
    if defined $error
    && !($Failed_callback && _is_same($Failed_callback->[0], $error));
  return;
}

sub _is_same ($first, $second) {
  return
      ref $first
    ? ref $second  && refaddr $first == refaddr $second
    : !ref $second && $first eq $second;
}

sub note_failure ($class, $error) {
  $Failed_callback = [
    $error,
    Sentry::Scope::Context->active,
    Sentry::Internal::Stacktrace::Registry->frames_for($error)
  ];
  return;
}

sub forget_failure ($class) {
  undef $Failed_callback;
  return;
}

# Mojo::IOLoop warns about errors of callbacks and keeps running. Checked
# on each registration: resetting the loop drops the subscription.
sub _watch_errors ($loop) {
  my $reactor = (ref $loop ? $loop : $loop->singleton)->reactor;

  # subscribers() creates the list, which would make errors non-fatal
  return $reactor->on(error => \&_on_reactor_error)
    if !$reactor->has_subscribers('error');

  # First: those before (e.g. Mojo::IOLoop's, which warns) may reset $@,
  # e.g. a __WARN__ handler with an eval. A new list: emit may be running
  # through the old one, e.g. a subscriber registering a timer.
  my @others = $reactor->subscribers('error')->@*;
  return if any { $_ == \&_on_reactor_error } @others;
  $reactor->unsubscribe('error');
  $reactor->on(error => $_) for \&_on_reactor_error, @others;
  return;
}

sub _on_reactor_error ($reactor, $message) {
  # Before anything can reset it
  my $thrown = $@;
  my $failed = $Failed_callback;
  undef $Failed_callback;

  my $reported = _capture_reactor_error($message, $thrown, $failed);

  # Errors nobody else handles are fatal, as without this subscriber
  return if $reactor->subscribers('error')->@* > 1;
  my $error = "@{[blessed $reactor]}: $message";
  Sentry::Integration::DieHandler->rethrow_reported($error) if $reported;
  die $error;
}

# Whether the error is reported to Sentry
sub _capture_reactor_error ($message, $thrown, $failed) {
  my $integration
    = Sentry::Internal::CallContext->current->integration(__PACKAGE__);
  # The subscription outlives a disabling
  return 0
    if !$integration
    || !$integration->capture_errors
    || $integration->is_disabled;

  guarded(sub {
    my ($error, $context) = _failure($message, $thrown, $failed);

    Sentry::Scope::Context->run(
      $context,
      sub {
        # In these scopes, e.g. by Mojolicious::Plugin::SentrySDK before it
        # left the application; a string captured elsewhere and thrown
        # here is another error
        my $isolation = Sentry::Scope->get_isolation_scope;
        return
          if Sentry::Internal::Exception->new(thrown => $error)
          ->is_reported($isolation);

        # Without the stack of the reactor, the same for every error. By
        # the client of these scopes, which captures it.
        my $hint  = { mechanism => { type => _MECHANISM_TYPE, handled => 0 } };
        my $event = Sentry::Internal::Client::ExceptionEvent->new(
          core =>
            Sentry::Internal::Client::Cores->of(Sentry::Scope->get_client),
          capture_site_stack => 0,
        )->event($error, $hint);
        Sentry::Internal::Stacktrace::Registry->mark_reported($error,
          $isolation);
        Sentry::Scope->get_current_scope->capture_event($event,
          { original_exception => $error, $hint->%* });
      }
    );
  });
  return 1;
}

# The reactor passes on a text ("I/O watcher failed: $@"): the exception
# stringified (the text of a verbose Mojo::Exception with source lines and
# trace), unknown to the registry of throws. The exception itself is still
# in $@: the reactor emits inside the eval that caught it. One that failed
# code of ours comes with the scopes it ran in; Mojolicious may have
# wrapped it (string) in the Mojo::Exception in $@. Only if neither is, the
# text is all there is.
sub _failure ($message, $thrown, $failed) {
  my $caught = _reports($message, $thrown) ? $thrown : undef;
  return ($caught // $failed->[0], $failed->[1])
    if $failed
    && _is_noted_throw($failed)
    && (_reports($message, $failed->[0])
      || defined $caught && _is_wrapping($caught, $failed->[0]));
  return ($caught // $message =~ s/\A[\w\/ ]+? failed: //r,
    Sentry::Scope::Context->active);
}

# Thrown anew since it was noted (e.g. the same message by a watcher of the
# reactor, which runs no callback of the loop), it is another failure. The
# throws are known only to the die handler.
sub _is_noted_throw ($failed) {
  my ($error, undef, $noted) = $failed->@*;
  my $frames = Sentry::Internal::Stacktrace::Registry->frames_for($error);
  return
      defined $frames
    ? defined $noted && refaddr $frames == refaddr $noted
    : !defined $noted;
}

sub _is_wrapping ($caught, $error) {
  return _is_same(Sentry::Internal::Exception->new(thrown => $caught)->reported,
    $error);
}

sub _reports ($message, $error) {
  return !!0 if !defined $error;
  my $text = "$error";
  return
       length $text
    && length $message >= length $text
    && substr($message, -length $text) eq $text;
}

# The child is a copy of the process. It ends with POSIX::_exit, which skips
# END blocks and with them the flush at exit. It works for the parent, so it
# stays in the parent's trace, also outside of requests, where a forked
# process would start one of its own.
sub _in_child ($child, $trace) {
  return sub (@args) {
    local $In_child_callback = 1;    ## no critic (Variables::ProhibitLocalVars)
    return Sentry::Scope->with_isolation_scope(sub ($isolation) {
      $isolation->propagation_context($trace);
      return Sentry::Internal::Guard->call(sub { $child->(@args) },
        \&_flush, \&_flush);
    });
  };
}

sub _flush (@) {
  Sentry::Scope->get_client->flush;
  return;
}

# The span ends when the parent gets the results
sub _subprocess_span ($instrumentation, $parent) {
  my $span = guarded(sub {
    my $active = $instrumentation->parent_span or return;
    return $instrumentation->start_child_span($active,
      { op => 'subprocess', description => 'Mojo::IOLoop::Subprocess' });
  }) or return $parent;

  return sub ($subprocess, $error, @results) {
    guarded(sub {
      # No pid when it could not fork
      $span->set_attribute('process.pid' => $subprocess->pid)
        if $subprocess->pid;
      $span->set_status(Sentry::Internal::SpanStatus->from_failed($error));
      $span->end;
    });
    return $subprocess->$parent($error, @results);
  };
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MojoIOLoop - Scopes and errors of Mojo::IOLoop callbacks

=head1 DESCRIPTION

Enabled by default.

Callbacks of L<Mojo::Promise> (C<then>, C<catch>, C<finally>, C<await> in
async subs), of L<Mojo::IOLoop> timers (C<timer>, C<recurring>,
C<next_tick>, as class or instance method) and of non-blocking
L<Mojo::UserAgent> requests run in the scopes that were in effect when they
were registered (see L<Sentry::SDK/"SCOPES">), not in those of whatever
runs the event loop when they are called. So data set in a callback stays
in its request, and events captured there get the request's data. Other
callbacks (e.g. of L<Mojo::EventEmitter> events, or watchers registered
with the reactor directly) can be bound with
L<Sentry::Scope/"bind_scopes">.

Exceptions of callbacks the event loop runs (timers, callbacks of
non-blocking requests, I/O watchers), which L<Mojo::IOLoop> only warns
about, are captured as unhandled with the mechanism
C<auto.function.mojo_reactor>, in the scopes the callback ran in. The
reactor hands them on as text; they are reported as the exception thrown
(its type and the frames of its throw), and not if it has been reported
already in the isolation scope it fails in, e.g. by
L<Mojolicious::Plugin::SentrySDK>. One whose throw is
unknown has no stack trace: that of the reactor is the same for every
error, Sentry groups it by type and value instead. Exceptions leaving a
L<Mojolicious> application served by Mojolicious's own servers (daemon,
prefork, hypnotoad) reach the reactor this way, e.g. when the exception
page fails.
Exceptions of promise callbacks reject the promise and are not captured
here. Errors nobody else subscribed to stay fatal (see
L<Mojo::Reactor/"error">).

When the process exits with events still being sent in the background
(e.g. a prefork worker stopped gracefully), the SDK runs the stopped loop
until Sentry has answered (see L<Sentry::SDK/"flush">). The callbacks of
timers, requests and promises above do not run then: the application has
ended. Events of
streams and other event emitters still do.

Runs of L<Mojo::IOLoop::Subprocess> are recorded as span (op C<subprocess>)
of the active span. The span ends when the parent callback gets the
results. The child runs in clones of the scopes the subprocess was started
in, and sends its events before it exits. Spans it starts are lost: their
root span lives in the parent, which sends its span tree. The child never sends events its parent
held back or had pending. Events captured in the child before its callback
starts are dropped: with Mojolicious before 9, resetting the loop in the
child runs callbacks of the parent's pending requests there (with
C<Premature connection close>), errors that did not happen in the parent.

It relies on internals of Mojolicious (the private
C<Mojo::IOLoop::Subprocess::_start>, the error event of the reactor and,
since Mojolicious 9, C<Mojo::Promise::AWAIT_ON_READY>). If they are
missing, it warns once and disables itself.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 async_context

Carry the scopes into callbacks. Default: 1.

=head2 capture_errors

Capture exceptions of event loop callbacks. Default: 1.

=head1 METHODS

=head2 process_event

Drops events of subprocess children captured before their callback
starts. See L<Sentry::Integration::Base/"process_event">.

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=head2 note_failure, forget_failure

  Sentry::Integration::MojoIOLoop->note_failure($error);
  Sentry::Integration::MojoIOLoop->forget_failure;

Internal, for L<Mojolicious::Plugin::SentrySDK>. C<note_failure>: code of
the SDK saw C<$error> leave the application; if the reactor reports this
throw next, it is captured in the scopes in effect at the note, as the
original exception. C<forget_failure> drops the note, e.g. when a request
starts.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.function.mojo_ioloop> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
