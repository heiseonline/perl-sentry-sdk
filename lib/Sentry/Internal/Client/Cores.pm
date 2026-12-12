package Sentry::Internal::Client::Cores;
use Sentry::Internal::Base;

use Hash::Util::FieldHash                ();
use Sentry::Internal::Client::Core::NoOp ();
use Sentry::Scope                        ();

# The core of each client: the public Sentry::Client hands out nothing
# internal. Apart from Sentry::Internal::Client::Core, so that the scopes
# find a core without loading the client and what it sends with (see
# t/loading-client.t). Entries go with their clients.
Hash::Util::FieldHash::fieldhash my %Core;

sub register ($class, $client, $core) {
  $Core{$client} = $core;
  return;
}

# Clients without a core of their own (Sentry::Client::NoOp, before init
# and without DSN) have the one doing nothing
sub of ($class, $client) {
  state $no_op = Sentry::Internal::Client::Core::NoOp->new;
  return $Core{$client} // $no_op;
}

# The core of the client in effect (see Sentry::Scope->get_client)
sub current ($class) {
  return $class->of(Sentry::Scope->get_client);
}

# The client in effect, for modules Sentry::Scope loads (e.g. spans)
sub current_client ($class) {
  return Sentry::Scope->get_client;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Cores - Internal: the core of each client

=head1 SYNOPSIS

  my $core = Sentry::Internal::Client::Cores->of($client);
  my $core = Sentry::Internal::Client::Cores->current;
  $core->record_lost_event($reason, $category);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Where a
call enters the SDK, it resolves the C<Sentry::Internal::Client::Core> of
the client in effect once (see C<Sentry::Internal::CallContext>) and
passes it inward. A L<Sentry::Client> registers its core as it is created;
any other client has a C<Sentry::Internal::Client::Core::NoOp>.

=cut
