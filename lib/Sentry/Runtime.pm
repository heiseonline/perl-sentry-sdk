package Sentry::Runtime;
use Sentry::Base;

use Carp            qw(croak);
use Exporter        qw(import);
use POSIX           ();
use Sentry::Process ();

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
my ($Server, $Web);
my %Graceful_stop;

# What relative entries of @INC meant when the SDK was loaded, after which
# the application may change its directory. POSIX, not Cwd: the sender
# process loads this module, too, and POSIX anyway.
my $Load_directory = POSIX::getcwd();

# A CGI server starts the process for one request, described by its
# environment from the start. Servers in Perl that put each request into
# %ENV (e.g. HTTP::Server::Simple::CGI) serve many: the SDK is loaded
# before. mod_perl only emulates CGI (GATEWAY_INTERFACE CGI-Perl/1.1).
my $Started_as_cgi = __PACKAGE__->has_cgi_environment;

# Called by the integrations once the process serves a request of $server,
# one of the constants
sub serves_requests ($class, $server) {
  croak "Unknown server $server" if !$Servers{$server};
  Sentry::Process->detect_fork;
  $Server = $server;
  $Web    = 1;
  return;
}

# Called by the web integrations when a request begins, and when they learn
# that the process runs a server, whose workers it may fork (e.g. a
# preforking server's manager). Unlike the server, forked children inherit
# it: the release health of such programs is that of their requests.
sub runs_web_application ($class) {
  $Web = 1;
  return;
}

sub is_web_application ($class) {
  return !!$Web;
}

# The server whose requests this process serves, undef for short processes
# (CGI, scripts) and those not told yet
sub server ($class) {
  Sentry::Process->detect_fork;
  return $Server;
}

# A forked child is told anew whether it serves requests
Sentry::Process->register_reset(Sentry::Process::RESET_RUNTIME,
  __PACKAGE__, sub { undef $Server });

# Called by the integrations of servers that a signal stops gracefully,
# e.g. QUIT for Mojo::Server::Prefork, once the server starts. Forked
# children inherit it: the workers of such a server are stopped alike.
sub stops_gracefully_on ($class, $signal) {
  croak "Unknown signal $signal" if !exists $SIG{$signal};
  $Graceful_stop{$signal} = 1;
  _ignore_graceful_stops_at_end();
  return;
}

# Perl undoes a handler the server set with local (Mojo::Server::Prefork)
# as soon as the process leaves the server's code: from then on, until the
# SDK's END block, such a signal would kill the process before it sent what
# is pending. END blocks run in the reverse order of their compilation, so
# one compiled now, after the application, runs before the application's.
# The gap before the first END block only an integration can close, as the
# Mojolicious plugin does for workers stopping gracefully.
my $Ignores_at_end;

sub _ignore_graceful_stops_at_end () {
  return if $Ignores_at_end++;
  eval <<~'PERL' or die $@;    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    END {
      my @signals = Sentry::Runtime->graceful_stop_signals;
      @SIG{@signals} = ('IGNORE') x @signals;
    }
    1;
    PERL
  return;
}

sub graceful_stop_signals ($class) {
  my @signals = sort keys %Graceful_stop;
  return @signals;
}

sub has_cgi_environment ($class) {
  return
       ($ENV{GATEWAY_INTERFACE} // '') =~ m{\ACGI/1\.\d+\z}
    && defined $ENV{REQUEST_METHOD}
    && !$ENV{MOD_PERL};
}

sub started_as_cgi ($class) {
  return $Started_as_cgi;
}

sub is_mod_perl2 ($class) {
  return ($ENV{MOD_PERL_API_VERSION} // 0) == 2
    || ($ENV{MOD_PERL} // '') =~ m{\Amod_perl/2\b};
}

# undef if it was unknown (e.g. removed)
sub load_directory ($class) {
  return $Load_directory;
}

# For tests
sub reset ($class) {
  ($Server, $Web) = (undef, undef);
  %Graceful_stop = ();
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

=head2 runs_web_application, is_web_application

Called by the web integrations when a request begins or a server starts,
and whether one did in this process or the parent it was forked from: its
release health is that of its requests then (see
L<Sentry::SDK/"RELEASE HEALTH">).

=head2 stops_gracefully_on, graceful_stop_signals

  Sentry::Runtime->stops_gracefully_on('QUIT');

Called by the integrations of servers that the signal stops gracefully,
once the server starts, and the signals they named, in this process or the
parent it was forked from. The SDK ignores them once the process exits:
from the first END block on (one compiled by the first call, so that it
runs before those of the application loaded until then), and while it
sends what is pending (see L<Sentry::SDK/"SENDING">). Programs that END
blocks start inherit the ignored signals. An integration may ignore them
earlier, e.g. L<Mojolicious::Plugin::SentrySDK> in a worker from the start
of its graceful stop.

=head2 has_cgi_environment, started_as_cgi

Whether %ENV describes a CGI request now, and whether it did when the SDK
was loaded: a process a CGI server started for one request.

=head2 is_mod_perl2

Whether the process is an interpreter of mod_perl 2.

=head2 load_directory

The working directory when the SDK was loaded, C<undef> if it was unknown:
what relative entries of C<@INC> refer to, also after the application
changed its directory.

=head2 reset

For tests.

=cut
