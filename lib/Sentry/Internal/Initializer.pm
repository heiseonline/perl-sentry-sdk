package Sentry::Internal::Initializer;
use Sentry::Internal::Base;

use Sentry::Env                            ();
use Sentry::Internal::AtExit               ();
use Sentry::Internal::Client::Cores        ();
use Sentry::Internal::Client::Integrations ();
use Sentry::Internal::Init                 ();
use Sentry::Internal::Logger               qw(logger);
use Sentry::Internal::Process              ();
use Sentry::Internal::Runtime              ();
use Sentry::Internal::Try                  qw(try_catch);
use Sentry::Options                        ();
use Sentry::Scope                          ();
use Sentry::SDK::Version                   ();
use Sentry::Uwe                            ();

# Invalid options die where Sentry::SDK->init was called
our @CARP_NOT = qw(Sentry::SDK);

# Sentry::SDK->init: the new client is built completely, its transport and
# integrations included, before it replaces the one in effect in a single
# step. Until then, code running (e.g. a request) keeps the client before;
# options that die leave it in effect. What follows the swap must not die
# halfway: an integration failing to set up is turned off, the others work.

sub init ($class, $given) {
  # Before the options are read: reading them has things to tell, too. An
  # invalid value dies below.
  logger->set_debug(Sentry::Env::flag($given->{debug}));

  my $version = $Sentry::SDK::Version::VERSION;
  my $options = Sentry::Options->for_init({
    $given->%*,
    _metadata => {
      ($given->{_metadata} // {})->%*,
      sdk => {
        name     => 'sentry.perl',
        packages => [{ name => 'cpan:Sentry-SDK', version => $version }],
        version  => $version,
      },
    },
  });

  my $client = ($options->dsn || $options->transport)
    && !_held_back($options) ? _new_client($options) : undef;
  my $core = $client && Sentry::Internal::Client::Cores->of($client);

  # Compiled before the swap. Their setup acts on the client in effect.
  _logging_failure('Preparing the integrations',
    sub { $core->prepare_integrations })
    if $core;

  my $global   = Sentry::Scope->get_global_scope;
  my $previous = $global->client;
  $global->set_client($client);

  _start($client, $previous, $options) if $client;

  # An empty DSN turns the SDK off on purpose
  _report_missing_dsn($options)
    if !$client && !defined $options->dsn && !$options->transport;

  # Events still queued in the previous client would be lost otherwise
  _logging_failure('Closing the previous client', sub { $previous->close });
  return;
}

# What needs the client in effect
sub _start ($client, $previous, $options) {
  my $core = Sentry::Internal::Client::Cores->of($client);

  # What waits for a client, e.g. a request a server integration began
  # without (CGI::Application::Plugin::Sentry initializes in it). Before
  # SENTRY_TRACE, as when the request began with a client: SENTRY_TRACE
  # then replaces the trace of its scope, not of its span.
  _logging_failure('Adopting the client',
    sub { Sentry::Internal::Init->client_made($client) });

  # A process started by a traced one, e.g. a job runner, continues its
  # trace (https://develop.sentry.dev/sdk/foundations/trace-propagation/).
  # Before the integrations: one may enter the scopes of a request.
  my $trace = Sentry::Env::get('SENTRY_TRACE');
  _logging_failure(
    'Continuing SENTRY_TRACE',
    sub {
      Sentry::Scope->get_isolation_scope->continue_trace({
        'sentry-trace' => $trace,
        baggage        => Sentry::Env::get('SENTRY_BAGGAGE')
      });
    }
  ) if defined $trace;

  _logging_failure('Setting up the integrations',
    sub { $core->setup_integrations });
  Sentry::Uwe->join_in($options);

  # The session of the program. A program serving requests has none, also
  # if found out only later (see capture_session of the core); one
  # initialized during a request (e.g. under mod_perl) would replace the
  # session of the request.
  _logging_failure(
    'Starting the session',
    sub {
      $core->continue_application_session(Sentry::Scope->get_isolation_scope,
        Sentry::Internal::Client::Cores->of($previous));
    }
    )
    if $options->auto_session_tracking
    && !Sentry::Internal::Runtime->is_web_application;
  return;
}

sub _logging_failure ($what, $code) {
  try_catch($code, sub ($error) { logger->error("$what failed: $error") });
  return;
}

# A client whose transport cannot be created would lose every event: the
# SDK stays off instead, as without DSN. Once per transport class:
# CGI::Application applications initialize per request, and errors may
# differ in details like addresses.
{
  my %warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::Internal::Initializer: transports warned about',
    sub { %warned = () }
  );

  sub _new_client ($options) {
    # Outside: a broken installation dies, as loading the SDK did
    require Sentry::Client;
    return try_catch(
      sub { Sentry::Client->new(options => $options) },
      sub ($error) {
        my $transport = $options->transport;
        chomp(my $message = "Sentry::SDK sends nothing: $error");
        logger->warn($message)
          if !$warned{ ref $transport || $transport // '' }++;
        return undef;
      }
    );
  }
}

# Tests must not fill a project with their errors because the environment
# they run in has a DSN (a developer's shell, CI). A transport of their
# own (Sentry::Test's) and a Sentry on the test's host
# (Sentry::Test::Server) are what tests send to: those are left alone.
# Held back, the SDK is disabled as without DSN
# (https://develop.sentry.dev/sdk/foundations/client/#concepts).
{
  my $logged;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::Internal::Initializer: tests running logged',
    sub { undef $logged }
  );

  sub _held_back ($options) {
    return !!0
      if $options->transport
      || !$options->is_test_run
      || $options->parsed_dsn->is_on_loopback;
    if (!$logged && logger->is_logging) {
      $logged = 1;
      logger->log('Sentry::SDK sends nothing: tests run (HARNESS_ACTIVE)'
          . ' and the DSN is not on this host; send_in_tests sends all the same'
      );
    }
    return !!1;
  }
}

use constant _NO_DSN => 'Sentry::SDK sends nothing: it has no DSN';

# Without a DSN outside of web requests is common (development, tests,
# commands); in a CGI or FastCGI request, or where an integration knows why
# it is missing, the DSN was meant to be there. Once per process:
# CGI::Application applications initialize per request, and children forked
# after an init in a startup file inherit the flag.
{
  my $warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::Internal::Initializer: missing DSN warned about',
    sub { undef $warned }
  );

  sub _report_missing_dsn ($options) {
    my $hint = Sentry::Internal::Client::Integrations->from_options($options)
      ->missing_dsn_hint;
    my $message
      = _NO_DSN
      . (
        defined $hint
        ? ". $hint"
        : ' (option dsn or environment variable SENTRY_DSN)');
    return logger->log($message)
      if !defined $hint && !exists $ENV{GATEWAY_INTERFACE};
    logger->warn($message) if !$warned++;
    return;
  }
}

# What is still pending is sent within shutdown_timeout when the process
# exits normally, also when a prefork worker is stopped gracefully. Run by
# the END block of Sentry::SDK.
# Spec: foundations/transport/#background-sending
Sentry::Internal::AtExit->register(
  Sentry::Internal::AtExit::END_SESSIONS,
  'Sentry::SDK session',
  sub {
    Sentry::Internal::Client::Cores->of(
      Sentry::Scope->get_global_scope->client)->end_application_session;
  }
);
Sentry::Internal::AtExit->register(
  Sentry::Internal::AtExit::FLUSH,
  'Sentry::SDK flush',
  sub {
    logger->warn('Not all events were sent before exit')
      if !Sentry::Scope->get_global_scope->client->flush;
  }
);

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Initializer - Internal: what Sentry::SDK->init does

=head1 SYNOPSIS

  Sentry::Internal::Initializer->init(\%options);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. C<init>
does what L<Sentry::SDK/"init"> documents: it builds the client of the
options, with its transport and integrations, and only then puts it on the
global scope, in one step. Invalid options die before anything changes. An
integration whose setup dies is turned off (and says so once); the other
integrations and the client work on.

Once the client is in effect, the code registered with
C<Sentry::Internal::Init> learns of it, before the integrations are set up
for it.

=cut
