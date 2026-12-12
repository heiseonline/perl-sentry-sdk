package Sentry::Integration::IOAsync;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash            qw(fieldhash);
use List::Util                       qw(none);
use mro                              ();
use Scalar::Util                     qw(blessed);
use Sentry::Instrumentation::Patcher ();
use Sentry::Scope::Context           ();

sub origin ($self) {'auto.function.io_async'}

# The loop's methods taking callbacks of the application. Those returning
# futures need nothing more (see Sentry::Integration::Future), but some
# keep callbacks given beside the future, also in hashes (open_process's
# stdout => { on_read => ... }).
use constant _LOOP_METHODS => qw(
  watch_io watch_time watch_idle watch_signal watch_process watch_child
  later attach_signal
  spawn_child open_process open_child run_process run_child
  connect listen resolve
);

# The loop classes IO::Async brings along; others are patched once an
# instance is created (see _patch_loop_class)
use constant _BUILTIN_LOOPS =>
  qw(IO::Async::Loop::Poll IO::Async::Loop::Select);

# Code of IO::Async itself and of the Net::Async::* modules built on it.
# Their watchers and notifiers serve the application's callbacks, which are
# bound on their way in, or futures: bound, they would keep the scopes of
# whoever came first (e.g. the resolver, created on its first use, or a
# pooled connection), their spans among them, as long as they live.
use constant _LIBRARY => qr/\A(?:IO|Net)::Async(?:::|\z)/;

# Notifier created by the application => the scopes it was created in, as
# a runner of code in them, for the methods of a subclass handling events
fieldhash my %Runner;

sub install ($self) {
  $self->patch('IO::Async::Loop', 'IO::Async::Loop', '__new',
    \&_patching_loop_class);
  Sentry::Instrumentation::Patcher::when_loaded(
    'IO::Async::Loop' => sub {
      my $loop = $IO::Async::Loop::ONE_TRUE_LOOP;
      $self->_patch_loop_class(blessed $loop // q{IO::Async::Loop});
    }
  );
  for my $class (_BUILTIN_LOOPS) {
    Sentry::Instrumentation::Patcher::when_loaded(
      $class => sub { $self->_patch_loop_class($class) });
  }

  $self->patch('IO::Async::Notifier', 'IO::Async::Notifier', 'new',
    \&_new_notifier);
  $self->patch('IO::Async::Notifier', 'IO::Async::Notifier', 'can_event',
    \&_event_handler_in_scopes,
    records => \&_is_method_of_application_notifier);
  return;
}

# Every loop class has watch_io of its own, and backends of CPAN (EV,
# Glib, ...) more. Only methods a class defines itself are patched, in
# place: IO::Async::Loop compares what an instance can() with its own
# methods to detect overrides.
sub _patching_loop_class ($integration, $context, $orig, $class, @args) {
  my $loop = $orig->($class, @args);
  $integration->_patch_loop_class(ref $loop) if blessed $loop;
  return $loop;
}

sub _patch_loop_class ($self, $class) {
  for my $loop_class (grep { $_->isa('IO::Async::Loop') }
    mro::get_linear_isa($class)->@*) {
    $self->patch('IO::Async::Loop', $loop_class, $_, \&_with_bound_callbacks,
      records => \&_called_by_application)
      for grep { _defines($loop_class, $_) } _LOOP_METHODS;
  }
  return;
}

sub _defines ($class, $method) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  return defined &{"${class}::$method"};
}

sub _with_bound_callbacks ($integration, $context, $orig, $loop, @args) {
  return $orig->($loop, map { _bound($_) } @args);
}

# Callbacks in a hash of parameters are bound in a copy: the caller may
# reuse it
sub _bound ($value) {
  return Sentry::Scope::Context->bind($value) if ref $value eq 'CODE';
  return $value
    if ref $value ne 'HASH' || none { ref eq 'CODE' } values $value->%*;
  return { map { ($_ => _bound($value->{$_})) } keys $value->%* };
}

# Configured callbacks (on_* of new and configure) are bound when the
# application sets them, also when it configures a notifier IO::Async
# created (the stream of a listener). Classes override configure and hand
# only what they do not know to their parent's: each one's is patched.
sub _new_notifier ($integration, $context, $orig, $class, @params) {
  my $by_application = _created_by_application();
  my $notifier
    = $orig->($class, $by_application ? map { _bound($_) } @params : @params);
  return $notifier if !blessed $notifier;

  $integration->_patch_notifier_class(ref $notifier);
  $Runner{$notifier}
    = Sentry::Scope::Context->bind(sub ($code, @event) { $code->(@event) })
    if $by_application;
  return $notifier;
}

sub _patch_notifier_class ($self, $class) {
  $self->patch('IO::Async::Notifier', $_, 'configure', \&_with_bound_callbacks,
    records => \&_called_by_application)
    for grep { $_->isa('IO::Async::Notifier') && _defines($_, 'configure') }
    mro::get_linear_isa($class)->@*;
  return;
}

# Methods of a subclass implementing events run in the scopes the
# application created the notifier in. Notifiers look them up, as
# configured callbacks, through can_event.
sub _is_method_of_application_notifier ($notifier, $event = undef, @) {
  return exists $Runner{$notifier} && !$notifier->{ $event // '' };
}

sub _event_handler_in_scopes ($integration, $context, $orig, $notifier, @args) {
  my $code = $orig->($notifier, @args);
  return $code if !$code;
  my $runner = $Runner{$notifier};
  return sub { $runner->($code, @_) };
}

sub _is_sdk_file ($file) {
  return
       $file eq __FILE__
    || $file eq $INC{'Sentry/Integration/Base.pm'}
    || Sentry::Instrumentation::Patcher::is_wrapper_file($file);
}

# Whether the caller of the patched method, past the SDK's wrappers, is not
# IO::Async itself
sub _called_by_application (@) {
  my $level = 1;
  while (my ($package, $file) = caller $level++) {
    return $package !~ _LIBRARY if !_is_sdk_file($file);
  }
  return !!0;
}

# Created by the application, also through constructors of IO::Async's
# classes calling their parent's (IO::Async::Timer->new) or named after it
# (IO::Async::Stream->new_for_stdin); not by other code of IO::Async, even
# if the application called it (the listener of $loop->listen, the
# resolver on its first use). The sub a call of the library came from is
# looked at before skipping the SDK's frames: a patched method (listen) is
# called from them.
sub _created_by_application () {
  my $level = 1;
  my $library_call;
  while (my ($package, $file, undef, $sub) = caller $level++) {
    return !!0 if $library_call && $sub !~ /::new(?:_\w+)?\z/;
    $library_call = 0;
    next       if _is_sdk_file($file);
    return !!1 if $package !~ _LIBRARY;
    $library_call = 1;
  }
  return !!0;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::IOAsync - Scopes of IO::Async callbacks

=head1 DESCRIPTION

Enabled by default, once L<IO::Async> is loaded.

Callbacks the application hands to L<IO::Async> run in the scopes that
were in effect when it handed them over (see L<Sentry::SDK/"SCOPES">), not
in those of whatever runs the loop when they are called. So data set in a
callback stays in its unit of work, and events and spans captured there get
its data and its trace:

=over

=item * callbacks given to methods of the loop: C<watch_io>,
C<watch_time>, C<watch_idle>, C<watch_signal>, C<watch_process>
(C<watch_child>), C<later>, C<attach_signal>,
C<spawn_child>, C<open_process>, C<open_child>, C<run_process>,
C<run_child>, C<connect>, C<listen> and C<resolve>, also those in hashes of
their parameters (C<< stdout => { on_read => ... } >> of C<open_process>),
with every loop class (the built-in ones, L<IO::Async::Loop::EV> and the
others)

=item * the callbacks of notifiers (L<IO::Async::Timer::Countdown>,
L<IO::Async::Stream>, L<IO::Async::Listener>, L<IO::Async::Process>,
L<IO::Async::Channel>, ...): the C<on_*> callbacks the application gives
to C<new> of a notifier it creates, also in hashes (C<stdout> of a
process), and to C<configure> of any notifier, also of one that IO::Async
created (the stream C<on_stream> of a listener gets), each in the scopes
of that call

=item * the methods of the application's subclasses of notifiers that
implement events (C<sub on_read>), in the scopes the notifier was created
in

=item * futures, which L<Sentry::Integration::Future> takes care of: of
the loop (C<delay_future>, C<timeout_future>, C<later> without callback),
of streams (C<read_until> etc.), of L<IO::Async::Function>, and of the
modules built on L<IO::Async> (L<Net::Async::HTTP> etc.)

=back

Watchers and notifiers that IO::Async and the C<Net::Async::*> modules
create themselves (the listener of C<< $loop->listen >>, the resolver, a
pooled connection) are not bound: they serve the callbacks and futures of
the application, bound on their way in, and would keep the scopes of
whoever came first as long as they live. Other libraries built on
IO::Async count as application: watchers they share are bound to the
scopes of their first user. Other callbacks can be bound with
L<Sentry::Scope/"bind_scopes">.

A bound callback keeps the scopes it was bound to, and with them their
span and its root span, as long as it is registered: a notifier the
application keeps beyond a request (a timer in a global variable) keeps
the request's scopes. Configure such callbacks outside of requests, or
bind them to other scopes yourself.

Callbacks are bound when they are registered; their arguments, return
values and exceptions are unchanged. Without an active client, nothing is
bound. The methods of a loop class are patched once the integration is
installed, for the built-in classes and that of
C<< IO::Async::Loop->new >>, or when a loop of another class is created
afterwards.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

C<auto.function.io_async> (see L<Sentry::Integration::Base/"origin">); the
integration records no spans of its own.

=back

=cut
