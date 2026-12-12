package Sentry::Integration::Coro;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation ();
use Sentry::Scope::Context  ();

sub origin ($self) {'auto.function.coro'}

# The ways to create a coro running Perl code. Exported functions: imported
# copies are redirected to the wrapper.
use constant _CREATORS => qw(async async_pool);

sub install ($self) {
  my %options = (imported => 1, relocate_messages => 0);
  $self->patch(
    Coro => 'Coro',
    $_, { arguments => \&_with_own_scopes }, %options
  ) for _CREATORS;
  # Not phased: the callback it gets and the one it returns belong
  # together, a failure between them would leave the application one of them
  $self->patch(
    Coro => 'Coro',
    'unblock_sub', { around => \&_unblocked_in_own_scopes }, %options
  );
  $self->patch(
    Coro => 'Coro',
    'new', { arguments => \&_new_with_own_scopes }, relocate_messages => 0
  );
  return;
}

# Coro checks its arguments itself: Coro->new without code is a valid
# target of transfer
sub _with_own_scopes ($integration, $context, $state, @args) {
  return @args ? (_in_own_scopes($args[0]), @args[1 .. $#args]) : ();
}

sub _new_with_own_scopes ($integration, $context, $state, $class, @args) {
  return ($class, _with_own_scopes($integration, $context, $state, @args));
}

# The callback runs later in a pooled coro started by a scheduler coro of
# Coro's own: it gets the scopes of each call of the returned callback
sub _unblocked_in_own_scopes ($integration, $context, $orig, @args) {
  my ($cb) = @args;
  return $orig->(@args) if ref $cb ne 'CODE';
  my $unblocked = $orig->(sub ($job, @job_args) { $job->(@job_args) });
  return sub {
    $unblocked->(
      Sentry::Instrumentation::guarded(sub { _in_own_scopes($cb) }) // $cb, @_
    );
  };
}

# A coro is a thread of its own, a unit of work with an isolation scope of
# its own: it starts with clones of the scopes in effect when it was
# created. The scheduler does not unwind `local`, so the coro puts its
# scopes in effect whenever it is entered and the others' back whenever it
# is left, with the blocks and tokens each is in. Its winders go with the
# coro's code, also in a pooled coro.
# Spec: foundations/state-management/scopes/#isolation-scope
sub _in_own_scopes ($code) {
  return $code if ref $code ne 'CODE';
  my $own = Sentry::Scope::Context->active->clone;
  return sub {
    my $others;
    Coro::on_enter(sub { $others = Sentry::Scope::Context->swap($own) });
    Coro::on_leave(sub { $own    = Sentry::Scope::Context->swap($others) });
    return $code->(@_);
  };
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Coro - Scopes of each Coro thread

=head1 DESCRIPTION

Enabled by default, once L<Coro> is loaded.

Every coro (thread) created with C<async>, C<async_pool> or C<< Coro->new
>> has scopes of its own (see L<Sentry::SDK/"SCOPES">): it starts with
clones of the scopes in effect when it was created. Data set in a coro
stays in it, scopes it switches (L<Sentry::SDK/with_isolation_scope>, a
framework's request) stay switched for it alone, and parallel coros do not
see each other's data, whichever runs when. Events and spans captured in a
coro get the data and the trace of the code that created it: spans it
starts are children of the span that was active then.

Callbacks made with C<unblock_sub> run in a pooled coro with clones of the
scopes they were called in; data they set does not reach the scopes of
their caller.

Every switch to and from a coro puts its scopes in effect and takes them
back (with C<Coro::on_enter> and C<Coro::on_leave>), which makes switches
slower; every new coro clones two scopes.

Coros created without an active client, and those of
L<Coro::State>, which run only by explicit C<transfer>, share the scopes
of whatever transferred to them, as without the integration; so do coros
created before the integration was installed, such as Coro's own. The
main program (C<$Coro::main>) has no winders: it sees the scopes that the
coros left in effect, its own unless such a coro switched them.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

C<auto.function.coro> (see L<Sentry::Integration::Base/"origin">); the
integration records no spans of its own.

=back

=cut
