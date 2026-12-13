package Sentry::Internal::Transport::SenderHost;
use Sentry::Internal::Base;

use Sentry::Internal::JSON                     qw(encode_json);
use Sentry::Internal::Process                  ();
use Sentry::Internal::Transport::SenderProcess ();

# The sender processes of this process, one per configuration, and the
# routes (Sentry::Internal::Transport::Routes) that settle what each
# leaves: those that handed it an envelope last. A sender outlives the
# transport that started it (e.g. after init with the same options): once
# the new transport sends, what the sender lost or did not get counts and
# goes as for it, and the transport it replaced is let go.
#
# Per process: a forked child starts senders of its own. The parent's
# sender ends with the parent, not with its children.
my $Hosted = Sentry::Internal::Process->per_process(sub { {} },
  sub ($inherited) { $_->{process}->detach for values $inherited->%* });

sub is_supported ($class) {
  return Sentry::Internal::Transport::SenderProcess->is_supported;
}

# Of a sender's configuration: the same for those that send alike
sub key_of ($class, $config) {
  return encode_json($config);
}

sub existing ($class, $key) {
  my $hosted = $Hosted->get->{$key} or return undef;
  return $hosted->{process};
}

# The sender of $key, made (not started) with %args if missing. $routes,
# which hand it an envelope, settle what it leaves from now on.
sub adopt ($class, $key, $routes, %args) {
  my $hosted = $Hosted->get->{$key}
    //= { process => Sentry::Internal::Transport::SenderProcess->new(%args) };
  $hosted->{routes} = $routes;
  return $hosted->{process};
}

# When a request ends: writes what the sockets did not take at once. What
# a sender found ended leaves is settled now: there may be no next event
# for long.
sub pump_all ($class) {
  for my $hosted (values $Hosted->get->%*) {
    $hosted->{routes}->settle($hosted->{process}) if $hosted->{process}->pump;
  }
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderHost - Internal: the sender processes of this process

=head1 DESCRIPTION

Internal, see C<Sentry::Internal::Transport::Route::SenderProcess>.

=cut
