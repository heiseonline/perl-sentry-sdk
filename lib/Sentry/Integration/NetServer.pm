package Sentry::Integration::NetServer;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation qw(guarded);

use Sentry::Scope ();

# The parent of a preforking Net::Server (e.g. Starman's master) serves no
# requests: without this, what it logs would wait for its exit. Its loop
# calls idle_loop_hook whenever a child reports or check_for_waiting
# seconds passed.
sub install ($self) {
  $self->patch(
    'Net::Server::PreForkSimple',
    'Net::Server::PreForkSimple',
    'idle_loop_hook',
    sub ($integration, $orig, @args) {
      guarded(sub { Sentry::Scope->get_client->send_due });
      return $orig->(@args);
    }
  );

  # Before every fork, the first ones included: each child would keep a
  # copy of the parent's connection
  $self->patch(
    'Net::Server',
    'Net::Server',
    'pre_fork_hook',
    sub ($integration, $orig, @args) {
      guarded(sub { Sentry::Scope->get_client->disconnect });
      return $orig->(@args);
    }
  );
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::NetServer - Sends what the parent of a preforking
Net::Server buffered

=head1 DESCRIPTION

Enabled by default. The parent process of a preforking L<Net::Server>
(L<Net::Server::PreFork>, L<Net::Server::PreForkSimple> and servers based
on them, e.g. the master of L<Starman> with C<--preload-app>) serves no
requests, so the logs and metrics it buffers would be sent only when it
exits. The integration sends them from the parent's loop once they are
due (see L<Sentry::Client/send_due>). Before each fork, it closes the
connection the parent opened, which each child would keep a copy of.

The loop calls C<idle_loop_hook> whenever a child reports and otherwise
every C<check_for_waiting> seconds (Starman: 1, Net::Server::PreFork: 10),
so what is due may wait that long. A server overriding C<idle_loop_hook>
without calling the inherited one sends at exit only.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=cut
