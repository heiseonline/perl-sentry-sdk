package Sentry::Integration::MojoIOLoop;
use Sentry::Base 'Sentry::Integration::Base';

use List::Util                      qw(none);
use Scalar::Util                    qw(blessed);
use Sentry::Integration::DieHandler ();
use Sentry::Guard                   ();
use Sentry::Integration::Patcher    ();
use Sentry::Logger                  ();
use Sentry::Scope                   ();
use Sentry::Util                    qw(is_exiting);

sub origin ($self) {'auto.function.mojo_ioloop'}

has async_context  => 1;
has capture_errors => 1;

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

# The exception of the last failed callback and the scopes it ran in, until
# the reactor reports it. The reactor reports it right after the callback
# died, as a string; the original keeps objects and the request's scopes.
# If a handler subscribed before ours dies, it stays until the next failure.
my $Failed_callback;

# The process forking a Mojo::IOLoop::Subprocess, while it does so, and
# whether the child's callback runs. Set with local: the child never returns
# from the fork, so it keeps them.
## no critic (Variables::ProhibitPackageVars)
our $Forking_pid;
our $In_child_callback = 0;
## use critic

sub setup_once ($self, $add_global_event_processor) {
  $add_global_event_processor->(\&_drop_phantom);
  $self->install;
  return;
}

# The child resets its loop before its callback starts. With Mojolicious
# before 9.0, that closes the connections it inherited, and callbacks of
# the parent's pending requests run in the child ("Premature connection
# close"): whatever they capture never happened in the parent and is
# dropped.
sub _drop_phantom ($event, $hint) {
  return $event
    if !defined $Forking_pid || $Forking_pid == $$ || $In_child_callback;

  Sentry::Logger::logger->log(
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
  Sentry::Integration::Patcher::when_loaded(
    $package => sub {
      $self->patch($package, $package, $_, $wrapper, %options)
        for grep { $_ ne 'AWAIT_ON_READY' || $package->can('AWAIT_GET') }
        $methods->@*;
    }
  );
  return;
}

# Called by the wrapper of the patched method: its caller is the caller of
# the method (see Sentry::Integration::Patcher)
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

sub _traced_subprocess ($integration, $orig, $subprocess, $child, $parent) {
  local $Forking_pid = $$;    ## no critic (Variables::ProhibitLocalVars)
  return $orig->(
    $subprocess,
    _in_child(
      $child,
      Sentry::Scope->get_isolation_scope->propagation_context->fix_ids
    ),
    $integration->_bind_loop_callback(
      $subprocess->ioloop, $integration->_subprocess_span($parent)
    )
  );
}

sub _with_bound_callbacks ($integration, $orig, $invocant, @args) {
  return $orig->($invocant, map { $integration->_bind($_) } @args);
}

sub _with_bound_loop_callbacks ($integration, $orig, $invocant, @args) {
  return $orig->($invocant, @args) if _is_request_to_sentry(@args);

  my $loop = $invocant->isa('Mojo::IOLoop') ? $invocant : 'Mojo::IOLoop';
  return $orig->(
    $invocant, map { $integration->_bind_loop_callback($loop, $_) } @args
  );
}

# The SDK's own requests (see Sentry::Transport::Sender::Mojo): no scopes to
# carry, no errors to capture, and their callbacks must also run while it
# sends at exit
sub _is_request_to_sentry ($tx = undef, @) {
  return !!(blessed $tx
    && $tx->isa('Mojo::Transaction')
    && $tx->req->headers->header('x-sentry-auth'));
}

# The callbacks of promises, which do not run after exit (see
# _bind_loop_callback): neither does the next tick settling a promise
sub _bind ($self, $cb) {
  return $cb if ref $cb ne 'CODE';
  my $unless_exiting = sub {
    return if is_exiting();
    return $cb->(@_);
  };
  return $self->async_context
    ? Sentry::Scope->bind_scopes($unless_exiting)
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
    return           if is_exiting();
    return $cb->(@_) if !$capture_errors;
    my $guard = Sentry::Guard->new(\&_note_failure);
    $cb->(@_);
    $guard->dismiss;
    return;
  };
  return $self->async_context
    ? Sentry::Scope->bind_scopes($callback)
    : $callback;
}

# While the reactor's eval unwinds the callback, in its scopes
sub _note_failure ($failed, $error) {
  $Failed_callback = [
    $error, Sentry::Scope->get_isolation_scope,
    Sentry::Scope->get_current_scope
    ]
    if defined $error;
  return;
}

# Mojo::IOLoop warns about errors of callbacks and keeps running. Checked
# on each registration: resetting the loop drops the subscription.
sub _watch_errors ($loop) {
  my $reactor = (ref $loop ? $loop : $loop->singleton)->reactor;

  # subscribers() creates the list, which would make errors non-fatal
  $reactor->on(error => \&_on_reactor_error)
    if !$reactor->has_subscribers('error')
    || none { $_ == \&_on_reactor_error } $reactor->subscribers('error')->@*;
  return;
}

sub _on_reactor_error ($reactor, $message) {
  my $failed = $Failed_callback;
  undef $Failed_callback;

  my $captured = _capture_reactor_error($message, $failed);

  # Errors nobody else handles are fatal, as without this subscriber
  return if $reactor->subscribers('error')->@* > 1;
  my $error = "@{[blessed $reactor]}: $message";
  Sentry::Integration::DieHandler->rethrow_reported($error) if $captured;
  die $error;
}

sub _capture_reactor_error ($message, $failed) {
  my $integration = Sentry::Scope->get_client->get_integration(__PACKAGE__);
  # The subscription outlives a disabling
  return 0
    if !$integration
    || !$integration->capture_errors
    || $integration->is_disabled;

  # Not ours: an I/O watcher of Mojo itself or one registered directly
  my ($error, @scopes)
    = $failed && _reports($message, $failed->[0])
    ? $failed->@*
    : (
      $message =~ s/\A[\w\/ ]+? failed: //r,
      Sentry::Scope->get_isolation_scope,
      Sentry::Scope->get_current_scope
    );

  Sentry::Integration::Base::guarded(sub {
    Sentry::Scope->use_scopes(
      @scopes,
      sub {
        Sentry::Scope->get_current_scope->capture_exception($error,
          { mechanism => { type => _MECHANISM_TYPE, handled => 0 } });
      }
    );
  });
  return 1;
}

sub _reports ($message, $error) {
  my $text = "$error";
  return
    length $message >= length $text && substr($message, -length $text) eq $text;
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
      return Sentry::Guard->call(sub { $child->(@args) }, \&_flush, \&_flush);
    });
  };
}

sub _flush (@) {
  Sentry::Scope->get_client->flush;
  return;
}

# The span ends when the parent gets the results
sub _subprocess_span ($self, $parent) {
  my $span = Sentry::Integration::Base::guarded(sub {
    return if !$self->tracing;
    my $active = Sentry::Scope->get_active_span or return;
    return $active->start_child({
      op          => 'subprocess',
      description => 'Mojo::IOLoop::Subprocess',
      origin      => $self->origin
    });
  }) or return $parent;

  return sub ($subprocess, $error, @results) {
    Sentry::Integration::Base::guarded(sub {
      # No pid when it could not fork
      $span->data({ 'process.pid' => $subprocess->pid }) if $subprocess->pid;
      $span->status($error ? 'internal_error' : 'ok');
      $span->finish;
    });
    return $subprocess->$parent($error, @results);
  };
}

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
C<auto.function.mojo_reactor>, in the scopes the callback ran in.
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
transaction lives in the parent. The child never sends events its parent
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

=head2 setup_once

Registers the event processor dropping events of subprocess children
captured before their callback starts, and calls C<install>. See
L<Sentry::Integration::Base/"setup_once">.

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.function.mojo_ioloop> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
