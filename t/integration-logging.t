use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::IntegrationLogs qw(integration_logs);
use Sentry::Integration::DieHandler;
use Sentry::Integration::Logging;
use Sentry::Internal::Severity;
use Sentry::SDK;
use Sentry::Transport::Memory;

# An application's own logging integration, e.g. for a logger the SDK
# does not know
package My::App::Logging {
  use parent -norequire, 'Sentry::Integration::Logging';
  sub origin  ($self) {'auto.log.my_app'}
  sub install ($self) { }
}

# Dies, as CGI::Application's call_hook, with a message made of the
# exception it caught
sub wraps ($code) {
  eval { $code->() };
  die "Wrapped: $@" if $@;
}

Sentry::Integration::DieHandler->register_rethrowing_sub('main::wraps',
  qr/Wrapped: /);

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

  # Logged as well, the object is not reported again
  it 'reports the exception a logged message wraps, once' => sub {
    my $transport   = Sentry::Transport::Memory->new;
    my $integration = My::App::Logging->new(event_level => 'error');
    Sentry::SDK->init({
      transport            => $transport,
      default_integrations => 0,
      integrations => [Sentry::Integration::DieHandler->new, $integration],
    });
    my $failure = bless {}, 'My::Failure';
    eval {
      wraps(sub { die $failure });
    };
    $integration->record('My.App', 'error', ["Request failed: $@"], ' ');
    $integration->record('My.App', 'error', [$failure],             ' ');
    $SIG{__DIE__} = undef;

    is_deeply [map { [map { $_->{type} } $_->{exception}{values}->@*] }
        $transport->events->@*], [['My::Failure']];
  };

  # The SDK's own integrations record its severities, applications strings:
  # the hooks get strings either way
  it 'hands the hooks levels as plain strings' => sub {
    my %seen;
    my sub seen ($kind, $data) {
      push $seen{$kind}->@*, [ref \$data->{level}, $data->{level}];
      return $data;
    }
    my $integration = My::App::Logging->new(
      level       => 'warning',
      event_level => 'warning',
      logs_level  => 'warning'
    );
    Sentry::SDK->init({
      transport            => Sentry::Transport::Memory->new,
      default_integrations => 0,
      integrations         => [$integration],
      enable_logs          => ['My::App::Logging'],
      before_breadcrumb    => sub ($crumb, $) { seen(breadcrumb => $crumb) },
      before_send          => sub ($event, $) { seen(event      => $event) },
      before_send_log      => sub ($log,   $) { seen(log        => $log) },
    });
    $integration->record('My.App', $_, ['disk full'], ' ')
      for Sentry::Internal::Severity::WARNING, 'warning';

    is_deeply \%seen,
      {
        breadcrumb => [[SCALAR => 'warning'], [SCALAR => 'warning']],
        event      => [[SCALAR => 'warning'], [SCALAR => 'warning']],
        log        => [[SCALAR => 'warn'],    [SCALAR => 'warn']],
      };
  };

  it 'takes the class from SENTRY_ENABLE_LOGS, too' => sub {
    local $ENV{SENTRY_ENABLE_LOGS} = 'Log4perl, My::App::Logging';
    is_deeply logs_sent(undef),
      [[info => 'started', 'My.App', 'auto.log.my_app']];
  };
};

runtests;
