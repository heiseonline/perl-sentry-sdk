package Sentry::Internal::Integration;
use Sentry::Internal::Base;

use Hash::Util::FieldHash qw(fieldhash);
use List::Util qw(any pairkeys);
use Scalar::Util qw(weaken);
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Process ();
use Sentry::Internal::Runtime ();
use Sentry::Internal::Try qw(try_catch);
use Sentry::Result ();

# The default integrations, each with what it instruments: the modules
# whose loading loads it, or a condition of the process. The code of the
# others is never compiled, which CGI scripts and workers would pay for
# at every start. The modules are those the integration patches; t/
# checks them against its install.
my @Defaults = (
  'Sentry::Integration::DieHandler' => \&_always,
  'Sentry::Integration::Modules' => \&_always,
  'Sentry::Integration::HiddenFrames' => [qw(
    Carp Devel::StackTrace Mojo::Exception
  )],
  'Sentry::Integration::DBI' => ['DBI'],
  'Sentry::Integration::DBIxClass' => [qw(
    DBIx::Class::Storage DBIx::Class::Storage::DBI
  )],
  'Sentry::Integration::MongoDB' => ['MongoDB::MongoClient'],
  'Sentry::Integration::Elasticsearch' => [
    map { "Search::Elasticsearch::Cxn::$_" } qw(HTTPTiny LWP NetCurl Hijk),
  ],
  'Sentry::Integration::NetLDAP' => ['Net::LDAP'],
  'Sentry::Integration::Redis' => [qw(Redis Redis::Fast)],
  'Sentry::Integration::CacheMemcached' => ['Cache::Memcached'],
  'Sentry::Integration::MojoUserAgent' => ['Mojo::UserAgent'],
  'Sentry::Integration::MojoTemplate' => ['Mojo::Template'],
  'Sentry::Integration::TemplateToolkit' => [qw(
    Template::Context Template::Document Template::Exception Template::Service
  )],
  'Sentry::Integration::LwpUserAgent' => ['LWP::UserAgent'],
  'Sentry::Integration::MojoIOLoop' => [qw(
    Mojo::Promise Mojo::IOLoop Mojo::UserAgent Mojo::IOLoop::Subprocess
  )],
  'Sentry::Integration::CGIApplication' => [qw(
    CGI::Application CGI::Application::Dispatch CGI::Application::Dispatch::PSGI
    CGI::Application::Dispatch::Regexp
  )],
  'Sentry::Integration::ModPerl' => sub {
    Sentry::Internal::Runtime->is_mod_perl2;
  },
  'Sentry::Integration::NetServer' => [qw(
    Net::Server Net::Server::PreForkSimple
  )],
  'Sentry::Integration::FCGI' => ['FCGI'],
  'Sentry::Integration::CGI' => sub {
    Sentry::Internal::Runtime->started_as_cgi;
  },
  'Sentry::Integration::MojoLog' => ['Mojo::Log'],
  'Sentry::Integration::Log4perl' => ['Log::Log4perl::Logger'],

  # Also backticks, through CORE::GLOBAL::readpipe, which it overrides
  # when loaded (see below)
  'Sentry::Integration::Subprocess' => \&_always,
  'Sentry::Integration::HttpTiny' => ['HTTP::Tiny'],
  'Sentry::Integration::SoapLite' => ['SOAP::Lite'],
  'Sentry::Integration::NetFTP' => ['Net::FTP'],
  'Sentry::Integration::NetSMTP' => ['Net::SMTP'],
  'Sentry::Integration::MIMELite' => ['MIME::Lite'],
  'Sentry::Integration::HTMLTemplate' => ['HTML::Template'],
  'Sentry::Integration::HTMLTemplatePro' => ['HTML::Template::Pro'],
  'Sentry::Integration::LibXSLT' => ['XML::LibXSLT'],
  'Sentry::Integration::ImageMagick' => [qw(Image::Magick Graphics::Magick)],
  'Sentry::Integration::NetAmazonS3' => ['Net::Amazon::S3'],
  'Sentry::Integration::AnyEvent' => [qw(
    AnyEvent AnyEvent::DNS AnyEvent::Handle
  )],
  'Sentry::Integration::AnyEventHTTP' => ['AnyEvent::HTTP'],
  'Sentry::Integration::Future' => ['Future'],
  'Sentry::Integration::IOAsync' => [qw(
    IO::Async::Loop IO::Async::Notifier IO::Async::Loop::Poll
    IO::Async::Loop::Select
  )],
  'Sentry::Integration::Coro' => ['Coro'],
  'Sentry::Integration::ArchiveZip' => ['Archive::Zip'],
  'Sentry::Integration::NetApnsSimple' => ['Net::APNS::Simple'],
  'Sentry::Integration::GraphQLClient' => ['GraphQL::Client'],
);
my @Default_classes = pairkeys @Defaults;
my %Instruments = @Defaults;

sub _always() {
  true;
}

my %Installed;

# Default integration class => the clients waiting for its module, in a
# field hash: an entry goes with its client
my %Waiting;

# Why an integration is turned off by the SDK: it cannot be compiled (e.g.
# a module it needs is not installed), or its setup died
use constant {
  UNLOADABLE => 'cannot load',
  SETUP_ONCE_FAILED => 'setup_once failed',
  SETUP_FAILED => 'setup failed',
};

# Integrations that failed to compile, logged once: class => failure
my %Unloadable;

# Integrations whose setup died, turned off
my %Failed;

Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  __PACKAGE__,
  sub {
    %Installed = ();
    %Waiting = ();
    %Unloadable = ();
    %Failed = ();
  },
);

sub default_classes($package) {
  return @Default_classes;
}

sub is_default($package, $class) {
  return exists $Instruments{$class};
}

# The modules the default integration $class instruments, none if a
# condition of the process decides
sub modules($package, $class) {
  my $instruments = $Instruments{$class};
  return ref $instruments eq 'ARRAY' ? $instruments->@* : ();
}

# Whether the default integration $class has something to instrument in
# this process now
sub is_due($package, $class) {
  my $instruments = $Instruments{$class} // return false;
  return false if exists $Unloadable{$class};
  return ref $instruments eq 'CODE'
    ? $instruments->()
    : any { $INC{_module_file($_)} } $instruments->@*;
}

# Compiles the integration $class, whose failure must not take the
# application down: a Sentry::Result of the class, or the failure
# UNLOADABLE
sub load($package, $class) {
  return $Unloadable{$class} // try_catch(
    sub {
      require (_module_file($class));
      Sentry::Result->ok($class);
    },
    sub ($error) {
      logger->error("Cannot load $class: $error");
      return $Unloadable{$class} = Sentry::Result->fail(
        UNLOADABLE,
        "$class: $error",
      );
    },
  );
}

# Sets $client's instance of the default integration $class up once one
# of its modules is loaded, also after init (e.g. by a require during a
# request). Conditions of the process are checked at each init instead.
sub defer($package, $class, $client) {
  my @modules = $package->modules($class) or return;

  my $armed = exists $Waiting{$class};
  my $waiting =
    $Waiting{$class} //= do {
      fieldhash my %clients;
      \%clients;
    };
  weaken($waiting->{$client} = $client);
  return if $armed;

  Sentry::Instrumentation::Patcher::when_loaded($_ => sub {
    $package->_loaded($class);
  }) for @modules;
  return;
}

# The first of $class's modules is loaded. The clients waiting for it may
# be gone since: a later init without the integration does not load it.
sub _loaded($package, $class) {
  my $waiting = delete $Waiting{$class} or return;
  my @clients = grep { defined } values $waiting->%*;
  return if !@clients || !$package->load($class)->is_ok;

  for my $client (@clients) {
    my $integration = Sentry::Internal::Client::Cores->of(
      $client,
    )->integrations->instance($class) or next;
    $package->setup([$integration], $client);
  }
  return;
}

# Patches are process-wide and installed once per integration class (which
# options apply is decided per call by the current client); setup runs for
# every client. Both may act on the client in effect (e.g. begin the
# request a FastCGI loop accepted before init): $client is.
sub setup($package, $integrations, $client = undef) {
  for my $integration ($integrations->@*) {
    if (!$Installed{ref $integration}++) {
      _run_step($integration, UNLOADABLE, sub {
        _load_instrumentation($integration);
      });
      _run_step($integration, SETUP_ONCE_FAILED, sub {
        $integration->setup_once;
      }) if !$Failed{ref $integration};
    }
    _run_step($integration, SETUP_FAILED, sub { $integration->setup($client) })
      if $client && !$Failed{ref $integration};
  }
  return;
}

# Now rather than by the first call the integration records: a require
# failing there would fail every call, or throw into the application's
sub _load_instrumentation($integration) {
  my $class =
    $integration->can('instrumentation_class') &&
    $integration->instrumentation_class or return;
  require (_module_file($class));
  return;
}

# An integration failing to set up must not take init and the other
# integrations down: it is turned off for the process, and says so once.
# Those of the option integrations need not be Sentry::Integration::Base.
sub _run_step($integration, $reason, $step) {
  try_catch($step, sub ($error) {
    my $class = ref $integration;
    return if $Failed{$class}++;
    my $failure = Sentry::Result->fail($reason, $error);
    return $integration->disable($failure)
      if $integration->isa('Sentry::Integration::Base');
    return $integration->disable($failure->message)
      if $integration->can('disable');
    logger->error("$class disabled: " . $failure->message);
  });
  return;
}

sub _module_file($module) {
  return $module =~ s{::}{/}gr . '.pm';
}

# For tests
sub waiting_clients($package, $class) {
  return scalar keys(($Waiting{$class} // {})->%*);
}

# Loaded with the SDK, as before the application's code is compiled:
# applications initializing at their first request (FastCGI workers) have
# compiled their backticks by then, which only an override existing at
# that time records
__PACKAGE__->load($_)
  for grep { $Instruments{$_} == \&_always } @Default_classes;

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration - Internal: the default integrations and their installation

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Holds the
default integrations with the modules each instruments, loads an
integration once one of its modules is loaded (also after C<init>), and
installs each integration class once per process. Which integrations a
client uses is L<Sentry::Internal::Client::Integrations>; the options are
documented in L<Sentry::SDK/"integrations">,
L<Sentry::SDK/"default_integrations"> and
L<Sentry::SDK/"disabled_integrations">; integrations are written with
L<Sentry::Integration::Base>.

=cut
