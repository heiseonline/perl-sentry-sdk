use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# Sentry::Client and what it loads (the event pipeline, the transport,
# HTTP::Tiny) cost a quarter of loading the SDK. A process without client
# (no DSN, tests, commands) never needs them: init loads them. Preforking
# servers load the application in their manager, but the plugins of
# CGI::Application initialize the SDK in the worker, at the first
# request: what every worker needs anyway must be loaded with the
# adapters of persistent servers, so that the workers share it.

my $Lib = "$FindBin::RealBin/../lib";

# Whether Sentry::Client is loaded after the code, in a process of its own
sub loads_client ($code) {
  my $out
    = `$^X -I$Lib -e '$code; print \$INC{q(Sentry/Client.pm)} ? 1 : 0' 2>&1`;
  return $out;
}

sub has ($module) {
  return !system "$^X -e 'require $module' 2>/dev/null";
}

describe 'Sentry::Client' => sub {
  it 'is not loaded with the SDK' => sub {
    is loads_client('use Sentry::SDK'), '0';
  };

  it 'is not loaded by init without DSN' => sub {
    is loads_client('use Sentry::SDK; Sentry::SDK->init({ dsn => q() })'),
      '0';
  };

  it 'is loaded by init with a DSN' => sub {
    is loads_client(
      'use Sentry::SDK; Sentry::SDK->init({ dsn => q(https://k@o1.ingest.example.com/1) })'
    ), '1';
  };

  it 'is loaded with Plack::Middleware::SentrySDK' =>
    { skip => has('Plack::Middleware') ? undef : 'Plack missing' } => sub {
      is loads_client('use Plack::Middleware::SentrySDK'), '1';
    };

  it 'is loaded with Mojolicious::Plugin::SentrySDK' =>
    { skip => has('Mojolicious') ? undef : 'Mojolicious missing' } => sub {
      is loads_client('use Mojolicious::Plugin::SentrySDK'), '1';
    };

  it 'is loaded with CGI::Application::Plugin::Sentry' =>
    { skip => has('CGI::Application') ? undef : 'CGI::Application missing' } =>
    sub {
      is loads_client('use CGI::Application::Plugin::Sentry'), '1';
    };
};

runtests;
