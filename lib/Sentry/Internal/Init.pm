package Sentry::Internal::Init;
use Sentry::Internal::Base;

# What learns of a client Sentry::SDK->init made, e.g. a request that
# began without one; in the order of registration
my @On_client;

sub on_client ($class, $code) {
  push @On_client, $code;
  return;
}

sub client_made ($class, $client) {
  $_->($client) for @On_client;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Init - Internal: what learns of the client init makes

=head1 SYNOPSIS

  Sentry::Internal::Init->on_client(sub ($client) { ... });

  # Sentry::Internal::Initializer
  Sentry::Internal::Init->client_made($client);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<on_client> registers code that L<Sentry::SDK/"init"> calls with the
client it made, once it is in effect and before it sets up the
integrations; C<client_made> calls it, in the order of registration. A
leaf: integrations loaded by C<Sentry::Internal::Initializer> register
here.

=cut
