package Sentry::Integration::AnyEvent;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation qw(guarded);

use Hash::Util::FieldHash            qw(fieldhash);
use List::Util                       qw(min pairmap);
use Scalar::Util                     ();
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::CallContext    ();
use Sentry::Scope::Context           ();

sub origin ($self) {'auto.function.anyevent'}

# Seconds between two checks for buffered data that is due
has send_due_interval => (default => 5);

# One per process, as setup_once runs once: not owned by the integration,
# which goes with its client when the SDK is initialized again
my $Send_due_timer;

# The watchers of AnyEvent's main API (AnyEvent->timer(cb => ...)) and of
# the AE API (AE::timer $after, $interval, $cb), which the backends define
# when AnyEvent detects them (EV: AE::timer is EV::timer)
use constant _WATCHERS => qw(io timer signal child idle);

# Callbacks AnyEvent::Handle keeps until data, an error or a timeout comes
use constant _HANDLE_SETTERS => map {"on_$_"}
  qw(error eof read drain starttls stoptls timeout rtimeout
  wtimeout);

# AnyEvent's own packages, which create watchers for the application's
# callbacks, bound on their way in (e.g. a handle's read watcher, the
# resolver's socket, the signal pipe). Bound, the watchers would keep the
# scopes of the first caller, its active span among them, as long as they
# live: some for the life of the process.
use constant _BINDS_ITSELF =>
  qr/\A(?:AE|AnyEvent(?:::(?:Base|DNS|Handle|Loop|Strict|Debug|Impl::\w+))?)\z/;

# The callbacks of the application behind the bound ones that methods return
# (AnyEvent::CondVar->cb, the setters of AnyEvent::Handle): they return what
# the application set, as without the SDK
fieldhash my %Original;

# The phases of the wrappers: callbacks bound on their way in, and those
# returned replaced by the application's again
use constant {
  _BOUND   => { arguments => \&_with_bound_callbacks },
  _WATCHER => { arguments => \&_with_bound_watcher },
  _LAST    => { arguments => \&_with_bound_last },
  _KEPT    =>
    { arguments => \&_with_kept_callbacks, result => \&_originals_returned },
};

sub install ($self) {
  my $bound = _BOUND;
  my $kept  = _KEPT;
  my $watch = _WATCHER;

  # Callbacks other code calls later, from whatever watcher fires then:
  # postponed ones from the first postponer's timer, condvar callbacks from
  # send, DNS replies from the resolver's socket, shared by all requests
  $self->patch(AnyEvent => @$_)
    for [AnyEvent => 'postpone', $watch], [AE => 'postpone', $watch],
    ['AnyEvent::CondVar::Base' => 'cb',    $kept],
    ['AnyEvent::CondVar::Base' => 'begin', $kept];
  $self->patch('AnyEvent::DNS', 'AnyEvent::DNS', $_, $bound)
    for qw(request wait_for_slot);

  # A handle reads with one watcher, started by the first read: the
  # callbacks of later reads run in the scopes they were registered in, not
  # in those of the first
  $self->patch('AnyEvent::Handle', 'AnyEvent::Handle',
    new => { arguments => \&_new_handle });
  $self->patch('AnyEvent::Handle', 'AnyEvent::Handle', $_, $kept)
    for _HANDLE_SETTERS;
  $self->patch('AnyEvent::Handle', 'AnyEvent::Handle', $_, _LAST)
    for qw(push_read unshift_read);

  Sentry::Instrumentation::Patcher::when_loaded(
    AnyEvent => sub {
      $self->_patch_methods;

      # Runs right away if AnyEvent has picked its backend already. Called
      # in void context: otherwise it returns a guard that unregisters the
      # callback once it is gone.
      AnyEvent::post_detect(sub {
        $self->_send_due_while_waiting;
        $self->_patch_backend;
      });
      return;
    }
  );
  return;
}

# The backends whose loops a timer does not keep running: they run until
# stopped (or a condvar is sent), or the timer is not counted (EV). POE's
# and UV's would never return.
use constant _UNTIED_LOOPS =>
  qr/\AAnyEvent::Impl::(?:EV|Perl|Glib|IOAsync|Tk)\z/;

# The periodic session flusher (Spec: telemetry/sessions/#pre-aggregation):
# a process waiting in its loop between requests (Twiggy, daemons) would
# hold its ended sessions until the next request or exit, which it never
# reaches when killed or stopped by a SIGTERM it does not handle. Created
# before the watchers are bound: it belongs to no request.
sub _send_due_while_waiting ($self) {
  return if $AnyEvent::MODEL !~ _UNTIED_LOOPS;

  # The backend's own, unbound even when the timer is armed again later
  check_due_after($self->send_due_interval, \&AE::timer);
  return;
}

# Armed again after each check, as the client and with it its
# batch_flush_interval may change: shorter batches must not wait for $max
sub check_due_after ($max, $new_timer,
  $context = Sentry::Internal::CallContext->current) {
  my $batches = $context->options->batch_flush_interval;
  my $timer   = $new_timer->(
    min($max, $batches // $max),
    0,
    sub {
      my $now = Sentry::Internal::CallContext->current;
      guarded(sub { $now->core->send_due });
      check_due_after($max, $new_timer, $now);
    }
  );

  # The application's loop ends once its own watchers are gone (EV::run)
  $timer->keepalive(0)
    if Scalar::Util::blessed($timer) && $timer->can('keepalive');
  $Send_due_timer = $timer;
  return;
}

# The wrappers of AnyEvent->timer and friends, which look the backend's
# method up per call: picking the backend deletes them, they come back
# afterwards
my %Wrapper;

sub _patch_methods ($self) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  for my $method (_WATCHERS, 'condvar') {
    my $name = "AnyEvent::$method";
    $self->patch(
      AnyEvent => 'AnyEvent',
      $method, $method eq 'condvar' ? _KEPT : _WATCHER
    );
    $Wrapper{$name} = \&{$name};
  }
  return;
}

# Once the backend is known its AE functions are in place. The default
# AnyEvent->condvar defines AE::cv on its first call.
sub _patch_backend ($self) {
  _restore_wrappers();
  AnyEvent->condvar;

  # Hot, and C code with EV: its messages need no relocating
  $self->patch(AnyEvent => 'AE', $_, _WATCHER, relocate_messages => 0)
    for _WATCHERS;
  $self->patch(AnyEvent => 'AE', cv => _KEPT, relocate_messages => 0);
  return;
}

sub _restore_wrappers () {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  *{$_} = $Wrapper{$_} for grep { !defined &{$_} } keys %Wrapper;
  return;
}

sub _with_bound_callbacks ($integration, $context, $state, @args) {
  return map { _bind($_) } @args;
}

sub _with_bound_watcher ($integration, $context, $state, @args) {
  return _registered_by_anyevent() ? @args : map { _bind($_) } @args;
}

# Whether the caller of the wrapped function, past the SDK's wrappers, is
# one of AnyEvent's own packages
sub _registered_by_anyevent () {
  my $level = 0;
  while (my ($package, $file) = caller $level++) {
    next
      if $file eq __FILE__
      || $file eq $INC{'Sentry/Internal/Phases.pm'}
      || $file eq $INC{'Sentry/Integration/Base.pm'}
      || Sentry::Instrumentation::Patcher::is_wrapper_file($file);
    return $package =~ _BINDS_ITSELF;
  }
  return !!0;
}

sub _with_bound_last ($integration, $context, $state, @args) {
  $args[-1] = _bind($args[-1]) if @args > 1;
  return @args;
}

sub _with_kept_callbacks ($integration, $context, $state, @args) {
  return map { _bind_kept($_) } @args;
}

sub _originals_returned ($integration, $context, $state, $outcome) {
  return map { _original($_) } $outcome->result;
}

# AnyEvent::Handle->new(on_read => $cb, connect => [...], ...)
sub _new_handle ($integration, $context, $state, $class, @args) {
  return ($class, @args) if @args % 2;
  return ($class, pairmap { ($a, $a =~ /\Aon_/ ? _bind_kept($b) : $b) } @args);
}

sub _bind ($cb) {
  return ref $cb eq 'CODE' ? Sentry::Scope::Context->bind($cb) : $cb;
}

sub _bind_kept ($cb) {
  return $cb if ref $cb ne 'CODE';
  my $bound = Sentry::Scope::Context->bind($cb);
  $Original{$bound} = $cb;
  return $bound;
}

sub _original ($value) {
  return ref $value eq 'CODE' ? $Original{$value} // $value : $value;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::AnyEvent - Scopes of AnyEvent callbacks

=head1 DESCRIPTION

Enabled by default, once L<AnyEvent> is loaded.

Callbacks registered with L<AnyEvent> run in the scopes that were in effect
when they were registered (see L<Sentry::SDK/"SCOPES">), not in those of
whatever runs the event loop when they are called. So data set in a
callback stays in its unit of work (e.g. a request of a server), and events
and spans captured there get its data and its trace. It works with every
backend (L<EV>, the pure-Perl L<AnyEvent::Loop> and the others), for:

=over

=item * watchers: C<< AnyEvent->timer >>, C<io>, C<idle>, C<signal>,
C<child> and their L<AE> counterparts (C<AE::timer> etc.), and
C<AE::postpone>

=item * condition variables: callbacks given to C<< AnyEvent->condvar >>,
C<AE::cv>, C<< $cv->cb >> and C<< $cv->begin >>

=item * L<AnyEvent::Handle>: the C<on_*> callbacks of the constructor and
their setters (C<on_read>, C<on_error>, C<on_eof>, ...), C<push_read> and
C<unshift_read>

=item * L<AnyEvent::DNS> requests, and with them the callbacks of
C<tcp_connect> of L<AnyEvent::Socket>, which runs on watchers and the
resolver

=back

Callbacks are bound when they are registered; their arguments, return
values and exceptions are unchanged, and methods returning a callback
(C<< $cv->cb >>, the setters of L<AnyEvent::Handle>) return the one the
application set. Without an active client, nothing is bound. Watchers that
AnyEvent's own modules create for callbacks bound on their way in (the
read watcher of a handle, the socket of the resolver) are not bound: they
would keep the scopes of whoever came first, for as long as they live.

The callback of C<tcp_server> runs in the scopes C<tcp_server> was called
in, like its watcher. C<push_write> takes no callbacks. The callback of
L<AnyEvent::HTTP>'s C<http_request> runs in the scopes of the request (see
L<Sentry::Integration::AnyEventHTTP>). Callbacks given to other modules run
in the scopes of the watcher or handle calling them, which are usually
those of the call; others can be bound with L<Sentry::Scope/"bind_scopes">.

While the loop waits, the integration checks every 5 seconds (or every
L<Sentry::SDK/"batch_flush_interval"> if shorter) for buffered data that
is due: the ended sessions of
requests, logs and metrics, which a process waiting for requests (Twiggy)
would otherwise keep until its next request or its exit. Its timer keeps
no loop running (C<EV::run> returns once the application's watchers are
gone). Not with the backends L<POE> and L<UV>, whose loops it would keep
running: there, they wait as before.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 FOR TESTS

For the SDK's own tests; not for applications.

=head2 send_due_interval

The seconds between two checks for buffered data that is due, 5 by
default.

=head2 check_due_after

  Sentry::Integration::AnyEvent::check_due_after($max, $new_timer);

Arms the check for due data with C<$new_timer>, called as C<AE::timer>,
after the shorter of C<$max> seconds and C<batch_flush_interval>, and again
after each check.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

C<auto.function.anyevent> (see L<Sentry::Integration::Base/"origin">); the
integration records no spans of its own.

=back

=cut
