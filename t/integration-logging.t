use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::IntegrationLogs qw(integration_logs);
use Sentry::Integration::Logging;
use Sentry::SDK;
use Sentry::Transport::Memory;

# An application's own logging integration, e.g. for a logger the SDK
# does not know
package My::App::Logging {
  use parent -norequire, 'Sentry::Integration::Logging';
  sub origin  ($self) {'auto.log.my_app'}
  sub install ($self) { }
}

describe 'Sentry::Integration::Logging' => sub {
  my sub logs_sent ($enable_logs) {
    my $transport   = Sentry::Transport::Memory->new;
    my $integration = My::App::Logging->new;
    Sentry::SDK->init({
      transport            => $transport,
      default_integrations => 0,
      integrations         => [$integration],
      defined $enable_logs ? (enable_logs => $enable_logs) : (),
    });
    $integration->record('My.App', 'info', ['started'], ' ');
    return integration_logs($transport);
  }

  # Spec: telemetry/logs/#auto-emitted-logs (an opt-in per integration)
  it 'sends Sentry logs of an own integration named by its class' => sub {
    is_deeply [logs_sent(['My::App::Logging']), logs_sent([])],
      [[[info => 'started', 'My.App', 'auto.log.my_app']], []];
  };

  it 'takes the class from SENTRY_ENABLE_LOGS, too' => sub {
    local $ENV{SENTRY_ENABLE_LOGS} = 'Log4perl, My::App::Logging';
    is_deeply logs_sent(undef),
      [[info => 'started', 'My.App', 'auto.log.my_app']];
  };
};

runtests;
