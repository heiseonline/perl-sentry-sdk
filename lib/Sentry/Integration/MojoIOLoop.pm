package Sentry::Integration::MojoIOLoop;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

use Sentry::Integration::Patcher ();
use Sentry::Scope                ();

has async_context => 1;

# The methods registering callbacks: catch() calls then() in Mojolicious 8
# and 9, AWAIT_ON_READY resumes async subs (Future::AsyncAwait) since 9.
# Mojo::IOLoop's are class and instance methods; the reactor runs their
# callbacks as timers. A non-blocking request calls back on the response.
use constant _CALLBACK_METHODS => (
  ['Mojo::Promise',   qw(then finally AWAIT_ON_READY)],
  ['Mojo::IOLoop',    qw(timer recurring next_tick)],
  ['Mojo::UserAgent', qw(start)],
);

sub install ($self) {
  for my $methods (_CALLBACK_METHODS) {
    my ($package, @methods) = $methods->@*;

    Sentry::Integration::Patcher::when_loaded(
      $package => sub {
        $self->patch($package, $package, $_, \&_with_bound_callbacks)
          for grep { $package->can($_) } @methods;
      }
    );
  }

  return;
}

sub _with_bound_callbacks ($integration, $orig, $invocant, @args) {
  return $orig->($invocant, map { $integration->_bind($_) } @args);
}

sub _bind ($self, $cb) {
  return $cb if ref $cb ne 'CODE' || !$self->async_context;
  return Sentry::Scope->bind_scopes($cb);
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

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 async_context

Carry the scopes into callbacks. Default: 1.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=cut
