package Sentry::Internal::Client::Hooks;
use Sentry::Internal::Base -base;

use Carp                     qw(croak);
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Try    qw(try_catch);

# https://develop.sentry.dev/sdk/foundations/client/hooks/
# The lifecycle hooks of a client: named events, emitted by the client,
# whose hooks run in the order of their registration. A hook that dies
# is logged and keeps neither the others nor the client from going on.
use constant {

  # The client is in effect: init made it and swapped it in. Its integrations
  # are set up after these hooks.
  AFTER_INIT => 'after_init',

  # The client sends what it holds, by flush or close, within their
  # deadline
  FLUSH => 'flush',

  # The client captures nothing anymore
  CLOSE => 'close',
};

use constant _EVENTS => { map { ($_ => !!1) } AFTER_INIT, FLUSH, CLOSE };

# The hooks every client gets, registered by code that waits for clients
# yet to be made (e.g. a request begun without one): event => [name, code]
my %Every_client;

# event => [[name, code], ...]
has _hooks => (is => 'lazy', default => sub { {} });

sub on ($self, $event, $name, $code) {
  _register($self->_hooks, $event, $name, $code);
  return $self;
}

# Hooks of all clients, before those a client registered. Without code,
# the hook of that name is removed.
sub on_every_client ($class, $event, $name, $code = undef) {
  if (!defined $code) {
    $Every_client{$event}
      = [grep { $_->[0] ne $name } ($Every_client{$event} // [])->@*];
    return;
  }
  _register(\%Every_client, $event, $name, $code);
  return;
}

# A hook of the same name replaces the one before, in its place
sub _register ($hooks, $event, $name, $code) {
  croak "No client hook point $event"                if !_EVENTS->{$event};
  croak "The client hook $name is no code reference" if ref $code ne 'CODE';
  my $list   = $hooks->{$event} //= [];
  my ($same) = grep { $list->[$_][0] eq $name } 0 .. $#$list;
  if (defined $same) { $list->[$same][1] = $code }
  else               { push $list->@*, [$name, $code] }
  return;
}

# The names of the hooks of an event, in the order they run
sub names ($self, $event) {
  return map { $_->[0] } $self->_of($event);
}

sub emit ($self, $event, @args) {
  croak "No client hook point $event" if !_EVENTS->{$event};
  for my $hook ($self->_of($event)) {
    my ($name, $code) = $hook->@*;
    try_catch(sub { $code->(@args) },
      sub ($error) { logger->error("The $event hook $name failed: $error") });
  }
  return;
}

sub _of ($self, $event) {
  return (($Every_client{$event} // [])->@*,
    ($self->_hooks->{$event} // [])->@*);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Hooks - Internal: the lifecycle hooks of a client

=head1 SYNOPSIS

  use Sentry::Internal::Client::Hooks ();

  $core->hooks->on(
    Sentry::Internal::Client::Hooks::FLUSH, 'My::Integration' => sub { ... });

  # For clients yet to be made
  Sentry::Internal::Client::Hooks->on_every_client(
    Sentry::Internal::Client::Hooks::AFTER_INIT,
    'My::Request' => sub ($client) { ... });

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
hook points of the
L<client lifecycle|https://develop.sentry.dev/sdk/foundations/client/hooks/>
of a C<Sentry::Internal::Client::Core>:

=over

=item AFTER_INIT

The client is in effect; called with it. Before its integrations are set
up and the program's session starts.

=item FLUSH

The client sends what it buffers, by C<flush> or C<close>, within their
deadline.

=item CLOSE

The client is closed: it captures nothing anymore.

=back

Hooks run in the order of their registration, those of every client
first; one of the same name replaces the one before, in its place. A hook
that dies is logged as an error and keeps the others from nothing.

=head1 METHODS

=head2 on

  $hooks->on($event, $name, $code);

=head2 on_every_client

  Sentry::Internal::Client::Hooks->on_every_client($event, $name, $code);

Hooks of all clients, also of those made later. Without C<$code>, removes
the hook of that name.

=head2 emit

  $hooks->emit($event, @args);

=head2 names

The names of the hooks of an event, in the order they run.

=cut
