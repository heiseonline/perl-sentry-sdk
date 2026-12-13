use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Tracing::HealthChecks qw(is_health_check);

# The names Sentry's inbound filter for health checks drops: its globs
# match whole transaction names, ignoring case
describe 'Sentry::Internal::Tracing::HealthChecks' => sub {
  it 'matches the names of health checks' => sub {
    my @names = (
      'GET /healthcheck',
      'GET /api/HealthCheck/db',
      'GET /health-check',
      'GET /heartbeat.json',
      'GET /health',
      'GET /api/health/',
      'HEAD /HEALTH',
      'GET /healthy',
      'GET /healthz',
      'GET /status/health_check',
      'GET /_health',
      'GET /[_health]',
      'GET /live',
      'GET /livez/',
      'GET /ready',
      'GET /readyz',
      'GET /ping',
      'GET /up',

      # Not always one: Sentry's filter drops it as well
      'GET /sign/up',

      'GET /actuator/health',
      'GET /actuator/health/db',
      'GET /manage/health/db',
      'healthcheck',
    );

    is_deeply [grep { !is_health_check($_) } @names], [];
  };

  it 'matches no other names' => sub {
    my @names = (
      'health',
      'healthz',
      'GET /health/bar',
      'GET /healthx',
      'GET /upload',
      'GET /pinged',
      'GET /already',
      'GET /delivery',
      'GET /live/stream',
      'GET /actuatorhealth',
      'GET /_health_mock',
      'GET /users/:id',
      '',
      undef,
    );

    is_deeply [grep { is_health_check($_) } @names], [];
  };
};

runtests;
