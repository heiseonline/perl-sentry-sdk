package Sentry::Runtime;
use Sentry::Base;

use Carp     qw(croak);
use Exporter qw(import);

# What the SDK knows about the process it runs in, told by the integrations
# that see it: whether it serves many requests, and with which server. A
# forked child is told anew: it may be a worker, or a short job.

our @EXPORT_OK = qw(FASTCGI MOD_PERL MOJO PSGI);

use constant {
  FASTCGI  => 'fastcgi',
  MOD_PERL => 'mod_perl',
  MOJO     => 'mojo',       # a server built on Mojo::IOLoop
  PSGI     => 'psgi',
};

my %Servers = map { ($_ => 1) } FASTCGI, MOD_PERL, MOJO, PSGI;
my ($Pid, $Server) = (0);

# Called by the integrations once the process serves a request of $server,
# one of the constants
sub serves_requests ($class, $server) {
  croak "Unknown server $server" if !$Servers{$server};
  ($Pid, $Server) = ($$, $server);
  return;
}

# The server whose requests this process serves, undef for short processes
# (CGI, scripts) and those not told yet
sub server ($class) {
  return $Pid == $$ ? $Server : undef;
}

# For tests
sub reset ($class) {
  ($Pid, $Server) = (0, undef);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Runtime - Internal: the kind of process the SDK runs in

=head1 DESCRIPTION

Internal. The integrations of servers that serve many requests per process
(L<Plack::Middleware::SentrySDK>, L<Sentry::Integration::FCGI>,
L<Sentry::Integration::ModPerl>, L<Mojolicious::Plugin::SentrySDK>) tell
it when the process serves a request; the transport decides by that
whether to send in a sender process (see
L<Sentry::SDK/"SENDING">).

=head2 serves_requests

  Sentry::Runtime->serves_requests(Sentry::Runtime::FASTCGI);

=head2 server

The constant of the server (C<FASTCGI>, C<MOD_PERL>, C<MOJO>, C<PSGI>)
whose requests this process serves, C<undef> if none.

=head2 reset

For tests.

=cut
