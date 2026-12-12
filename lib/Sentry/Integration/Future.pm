package Sentry::Integration::Future;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use overload               ();
use Scalar::Util           qw(blessed reftype);
use Sentry::Scope::Context ();

sub origin ($self) {'auto.function.future'}

# Future's own hook for this (see Future/"wrap_cb"): Future::PP and
# Future::XS call it for every callback they save on a pending future,
# await of Future::AsyncAwait included. Callbacks of futures already done
# run right away, in the scopes in effect.
sub install ($self) {
  $self->patch(Future => 'Future', 'wrap_cb', \&_bound_callback);
  return;
}

# The hook is experimental: what else it may get one day goes along
sub _bound_callback ($integration, $context, $orig, @args) {
  my $wrapped = $orig->(@args);
  return _callable($wrapped)
    ? Sentry::Scope::Context->bind($wrapped)
    : $wrapped;
}

sub _callable ($value) {
  return (reftype $value // '') eq 'CODE'
    || !!(blessed $value && overload::Method($value, '&{}'));
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Future - Scopes of Future callbacks

=head1 DESCRIPTION

Enabled by default, once L<Future> is loaded.

Callbacks of a pending L<Future> (C<on_done>, C<on_fail>, C<on_ready>,
and those of the methods returning a new future: C<then>, C<else>,
C<catch>, C<followed_by>, C<transform> etc.) run in the scopes that were in effect when they were registered (see
L<Sentry::SDK/"SCOPES">), not in those of whatever settles the future. So
does an async sub of L<Future::AsyncAwait> after each C<await> of a
L<Future>: it goes on in the scopes it awaited in. Data set in a callback
stays in its unit of work, and events and spans captured there get its
data and its trace. This covers the futures of every module built on
L<Future>: L<IO::Async> (see also L<Sentry::Integration::IOAsync>),
L<Net::Async::HTTP> and the others.

It uses the hook L<Future> provides for this (L<Future/"wrap_cb">), with
L<Future::PP> as with L<Future::XS>. Callbacks registered on a future that
is already settled run right away, in the scopes in effect. Those of
C<on_cancel>, which do not pass the hook, run in the scopes of whatever
cancels the future. Without an
active client, nothing is bound. With a L<Future> older than 0.31, which
lacks the hook, the integration warns once and disables itself.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

C<auto.function.future> (see L<Sentry::Integration::Base/"origin">); the
integration records no spans of its own.

=back

=cut
