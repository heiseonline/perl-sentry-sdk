package Sentry::Internal::Transport::Route::SenderProcess;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Route';

use List::Util                                 qw(any);
use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::Runtime                  ();
use Sentry::Internal::Transport::ClientReports qw(QUEUE_OVERFLOW);
use Sentry::Internal::Transport::Protocol      ();
use Sentry::Internal::Transport::Route::Offer  qw(DECLINED TAKEN);
use Sentry::Internal::Type                     qw(instance_of);

# Handed to the sender process of this process (see
# Sentry::Internal::Transport::SenderProcess, loaded with the first
# process serving requests, as is Sentry::Internal::Transport::SenderHost).
# Declined while there is none, as when it cannot start: then the caller
# sends.

# The servers that get a sender process without asking. Not mod_perl: its
# many workers would each pay the 15 to 25 MB of a sender process. Not
# Mojo::IOLoop, which sends in the background itself.
use constant _BY_DEFAULT => {
  map { ($_ => 1) } Sentry::Internal::Runtime::FASTCGI,
  Sentry::Internal::Runtime::PSGI
};

has connection => (
  required => 1,
  isa      => instance_of('Sentry::Internal::Transport::Connection')
);

# The options of the same name (see Sentry::SDK)
has 'background_sender';
has $_ => (required => 1)
  for qw(shutdown_timeout transport_queue_size batch_flush_interval);

# What the sender process needs to send alike (see
# Sentry::Internal::Transport::SenderProcess::Main). Made once: the
# attributes do not change once sending started.
has config => (
  is      => 'lazy',
  default => sub ($self) {
    my $connection = $self->connection;
    return {
      $self->protocol->config->%*,
      proxy       => $connection->proxy,
      ssl_options => $connection->ssl_options,
      map { ($_ => $self->$_) }
        qw(shutdown_timeout transport_queue_size batch_flush_interval),
    };
  }
);

sub _host () {
  require Sentry::Internal::Transport::SenderHost;
  return 'Sentry::Internal::Transport::SenderHost';
}

has _key => (
  is      => 'lazy',
  default => sub ($self) {
    _host()->key_of($self->config);
  }
);

# Whether this process sends in a sender process
sub is_wanted ($self) {
  my $server = Sentry::Internal::Runtime->server // return !!0;
  return !!0 if !($self->background_sender // _BY_DEFAULT->{$server});
  return _host()->is_supported;
}

# The sender process this process sends in, if it has one
sub existing ($self) {
  return undef if !$self->is_wanted;
  return _host()->existing($self->_key);
}

# The one it sends in, made (not started) if missing. What it leaves is
# settled by $routes from now on: those that hand it envelopes last.
sub adopt ($self, $routes) {
  return undef if !$self->is_wanted;
  return _host()->adopt(
    $self->_key, $routes,
    config     => $self->config,
    queue_size => $self->transport_queue_size
  );
}

# One not made yet would be usable
sub is_open ($self, $routes) {
  return !!0 if !$self->is_wanted;
  my $process = _host()->existing($self->_key);
  return !$process || $process->is_usable;
}

# What it leaves the caller settles (see leftovers)
sub offer ($self, $envelope, $routes) {
  my $process = $self->adopt($routes);
  return TAKEN
    if _has_only_sessions($envelope) && $process->send_sessions($envelope);
  return $self->_hand_over($process, $envelope);
}

sub _has_only_sessions ($envelope) {
  my $items = $envelope->items;
  return $items->@* && !any { $_->type ne 'sessions' } $items->@*;
}

# Taken or dropped, unless the sender cannot take any now
sub _hand_over ($self, $process, $envelope) {
  my $protocol = $self->protocol;
  $protocol->add_client_report($envelope);
  return TAKEN    if $process->send($envelope);
  return DECLINED if !$process->is_usable;
  logger->warn(
    'Sender process busy, dropping '
      . Sentry::Internal::Transport::Protocol->describe($envelope),
    __PACKAGE__
  );
  $protocol->record_lost(QUEUE_OVERFLOW, $envelope);
  return TAKEN;
}

# Records what $process lost; returns what it did not get, for the caller
# to send
sub leftovers ($self, $process) {
  for my $lost ($process->take_lost) {
    my ($reason, $envelope) = $lost->@*;
    logger->warn(
      'Dropping '
        . Sentry::Internal::Transport::Protocol->describe($envelope)
        . ': the sender process lost it',
      __PACKAGE__
    );
    $self->protocol->record_lost($reason, $envelope);
  }
  return $process->take_unsent;
}

sub waiting ($self) {
  return 'handed over';
}

sub waiting_logs ($self) {
  my $process = $self->existing or return 0;
  return $process->logs;
}

# It counts the sessions items of request sessions and sends them every
# minute (see Sentry::Internal::Transport::SenderProcess::Main), also while
# this process waits for requests
sub aggregates_sessions ($self) {
  return !!1;
}

sub is_healthy ($self) {
  my $process = $self->existing or return !!1;
  return $process->is_healthy;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Route::SenderProcess - Internal: hands envelopes to the sender process

=head1 DESCRIPTION

Internal, see C<Sentry::Internal::Transport::Routes>.

=cut
