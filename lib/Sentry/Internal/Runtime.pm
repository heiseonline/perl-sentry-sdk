package Sentry::Internal::Runtime;
use Sentry::Internal::Base;

use Carp                      qw(croak);
use Config                    qw(%Config);
use Exporter                  qw(import);
use POSIX                     ();
use Sentry::Internal::Process ();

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
my %Ignored_after_server;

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
  Sentry::Internal::Process->detect_fork;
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
  Sentry::Internal::Process->detect_fork;
  return $Server;
}

# A forked child is told anew whether it serves requests
Sentry::Internal::Process->register_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__,
  sub { undef $Server },
  tests => sub {
    undef $_ for $Server, $Web;
    %Ignored_after_server = ();
  }
);

# The values of %SIG when the SDK was loaded, before any server ran: a
# server that sets its handlers with local (Mojo::Server::Prefork,
# Mojo::Server::Hypnotoad) saves these, and perl puts them back as the
# process leaves the server's code, before any END block.
my %Outside_server = map { ($_ => \$SIG{$_}) } grep { !/\A__/ } keys %SIG;
my %Signal_number;
@Signal_number{ split ' ', $Config{sig_name} } = split ' ', $Config{sig_num};

# Called by the integrations of servers while the server runs, with the
# signals it handles that must not end the process while it exits: those
# asking for a graceful stop or for more or fewer workers, not INT or TERM.
# Of these, the ones the server set with local by now are ignored from when
# the process leaves the server's code: there perl puts back the handler
# from before the server, by default one that kills or suspends the
# process before it sent what is pending. Once per signal: forked children
# (the workers) inherit the value perl puts back, as do programs the
# process starts once it left the server.
sub ignores_after_server ($class, @signals) {
  for my $signal (@signals) {
    croak "Unknown signal $signal" if !exists $SIG{$signal};
    next                           if $Ignored_after_server{$signal};
    my $outside = $Outside_server{$signal};
    next if !$outside || $outside == \$SIG{$signal};
    _ignore_outside_server($signal, $outside) or next;
    $Ignored_after_server{$signal} = 1;
  }
  return;
}

# The value perl puts back becomes IGNORE; the server's handler, set again,
# stays in effect until then. Not a handler that does nothing: perl's main
# resets those to the default before END blocks run. A signal arriving in
# between is lost: setting IGNORE discards it, also while it is blocked;
# blocked, it cannot arrive before. False if the signal cannot be blocked.
sub _ignore_outside_server ($signal, $outside) {
  my $before  = POSIX::SigSet->new;
  my $blocked = POSIX::sigprocmask(POSIX::SIG_BLOCK(),
    POSIX::SigSet->new($Signal_number{$signal}), $before);
  return !!0 if !$blocked;
  my $handler = $SIG{$signal};
  $$outside = 'IGNORE';
  $SIG{$signal} = $handler;    ## no critic (Variables::RequireLocalizedPunctuationVars)
  POSIX::sigprocmask(POSIX::SIG_SETMASK(), $before);
  return !!1;
}

sub signals_ignored_after_server ($class) {
  my @signals = sort keys %Ignored_after_server;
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

# TODO: goes once t/lib/Local/SenderProcess.pm, which the change of the
# sender's protocol rewrites, calls Sentry::Internal::Process->reset_for_tests
sub reset ($class) {
  Sentry::Internal::Process->reset_for_tests;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Runtime - Internal: the kind of process the SDK runs in

=head1 DESCRIPTION

Internal. The integrations of servers that serve many requests per process
(L<Plack::Middleware::SentrySDK>, L<Sentry::Integration::FCGI>,
L<Sentry::Integration::ModPerl>, L<Mojolicious::Plugin::SentrySDK>) tell
it when the process serves a request; the transport decides by that
whether to send in a sender process (see
L<Sentry::SDK/"SENDING">).

=head2 serves_requests

  Sentry::Internal::Runtime->serves_requests(Sentry::Internal::Runtime::FASTCGI);

=head2 server

The constant of the server (C<FASTCGI>, C<MOD_PERL>, C<MOJO>, C<PSGI>)
whose requests this process serves, C<undef> if none.

=head2 runs_web_application, is_web_application

Called by the web integrations when a request begins or a server starts,
and whether one did in this process or the parent it was forked from: its
release health is that of its requests then (see
L<Sentry::SDK/"RELEASE HEALTH">).

=head2 ignores_after_server, signals_ignored_after_server

  Sentry::Internal::Runtime->ignores_after_server(qw(QUIT TTIN TTOU USR2));

Called by the integrations of servers while the server runs, with the
signals the server handles that must not end the process while it exits.
Of those, the ones the server has set with C<local> by then, as
L<Mojo::Server::Prefork> does, are ignored from when the process leaves the
server's code: perl puts back the handler from before the server there,
before any C<END> block, and the SDK made that one C<IGNORE>, which
programs the process starts from then on inherit. A handler the
application had set before the server is replaced as well. The server's
own handler stays in effect until then. Each signal is taken over once per
process and the children forked after; C<signals_ignored_after_server>
returns these signals.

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

For tests: L<Sentry::Internal::Process/reset_for_tests>, which replaces it.

=cut
