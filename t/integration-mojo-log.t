use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::IntegrationLogs qw(integration_logs);
use Local::NeedsMojolicious;
use Local::Recorded qw(breadcrumbs);

use Fixture::MojoLog ();
use Local::Capture qw(capture);
use Mojo::Exception;
use Mojo::Log;
use Mojolicious;
use Sentry::Integration::Logging;
use Sentry::Integration::MojoLog;
use Sentry::Internal::JSON qw(decode_json encode_json json_false json_true);
use Sentry::SDK;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Test::Mojo;
use Sentry::Internal::Process ();

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# Callbacks as messages since Mojolicious 8.17, trace since 9.0
my $HAS_CALLBACKS = eval {
  Mojolicious->VERSION('8.17');
  1;
};
my $HAS_TRACE = Mojo::Log->can('trace');

my $transport;
my $output = '';

package My::MojoLog {
  use parent -norequire, 'Sentry::Integration::MojoLog';
}

sub init(%options) {
  my $sdk_options = delete $options{sdk} // {};
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({
    $sdk_options->%*,
    transport => $transport,
    integrations => [
      Sentry::Integration::MojoLog->new(event_level => 'error', %options),
    ],
  });
  return;
}

sub new_log(%attributes) {
  open my $handle, '>', \$output or die $!;
  return Mojo::Log->new(
    handle => $handle,
    format => sub { "@_[1..$#_]\n" },
    %attributes,
  );
}

# What the events say about the log messages
sub events() {
  return [map { summary(decode_json(encode_json($_))) } $transport->events->@*];
}

sub summary($event) {
  my %summary = map { ($_ => $event->{$_}) }
    grep { exists $event->{$_} }
    qw(level logger logentry);
  $summary{exception} = [
    map {
      +{ $_->%{qw(type value)}, mechanism => $_->{mechanism} }
    } $event->{exception}{values}->@*,
  ] if $event->{exception};
  return \%summary;
}

sub crumb($level, $message, $category = 'main') {
  return {
    timestamp => EPOCH,
    type => 'log',
    level => $level,
    category => $category,
    message => $message,
  };
}

sub message_event($level, $message, $logger = 'main') {
  return {
    level => $level,
    logger => $logger,
    logentry => { message => $message },
  };
}

describe 'Sentry::Integration::MojoLog' => sub {
  my $clock;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    $output = '';
    Sentry::Internal::Process->reset_for_tests;
    init();
    Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
  };

  after each => sub { $clock->unfreeze };

  it 'records breadcrumbs from info and events from error on' => sub {
    my $log = new_log(level => 'debug');
    $log->debug('details');
    $log->info('started', 'twice');
    $log->warn('slow');
    $log->error("failed\n");
    $log->fatal('gone');

    is_deeply [events(), breadcrumbs()],
      [
        [message_event(error => 'failed'), message_event(fatal => 'gone')],
        [
          crumb(info => 'started twice'),
          crumb(warning => 'slow'),
          crumb(error => 'failed'),
          crumb(fatal => 'gone'),
        ],
      ];
  };

  it 'leaves the output as it is' => sub {
    my $log = new_log(level => 'debug');
    $log->info('started', 'twice');
    $log->error('failed');
    my $with_sdk = $output;

    init(level => undef, event_level => undef);
    $output = '';
    my $without = new_log(level => 'debug');
    $without->info('started', 'twice');
    $without->error('failed');

    is $with_sdk, $output;
  };

  it 'records only what the log writes at its level' => sub {
    my $log = new_log(level => 'error');
    $log->warn('slow');
    $log->error('failed');

    is_deeply [events(), breadcrumbs()],
      [[message_event(error => 'failed')], [crumb(error => 'failed')]];
  };

  it 'takes the thresholds of its options' => sub {
    init(level => 'warning', event_level => undef);
    my $log = new_log;
    $log->info('started');
    $log->warn('slow');
    $log->fatal('gone');

    is_deeply [events(), breadcrumbs()],
      [[], [crumb(warning => 'slow'), crumb(fatal => 'gone')]];
  };

  it 'records debug messages from level debug on' => sub {
    init(level => 'debug');
    my $log = new_log;
    $log->debug('details');
    $log->trace('more') if $HAS_TRACE;

    is_deeply breadcrumbs(), [
      crumb(debug => 'details'),
      $HAS_TRACE ? crumb(debug => 'more') : (),
    ];
  };

  it 'names the package logging as logger' => sub {
    my $log = new_log;

    package My::App::Orders {
      sub fail($log) {
        $log->error('no stock');
      }
    }
    My::App::Orders::fail($log);

    is_deeply [events(), breadcrumbs()],
      [
        [message_event(error => 'no stock', 'My::App::Orders')],
        [crumb(error => 'no stock', 'My::App::Orders')],
      ];
  };

  describe 'with ignored loggers' => sub {
    before each => sub {
      Sentry::Integration::Logging->ignore_logger('My::Noisy::*');
    };
    after each => sub {
      Sentry::Integration::Logging->unignore_logger('My::Noisy::*');
    };

    it 'records none of them' => sub {
      my $log = new_log;

      package My::Noisy::Part {
        sub fail($log) {
          $log->error('noise');
        }
      }
      My::Noisy::Part::fail($log);
      $log->error('kept');

      is_deeply [events(), breadcrumbs()],
        [[message_event(error => 'kept')], [crumb(error => 'kept')]];
    };
  };

  # Mojo::Log's names differ from Sentry's
  it 'warns about thresholds that are no severity' => sub {
    my (undef, $stderr) = capture {
      Sentry::Integration::MojoLog->new(
        level => 'warn',
        event_level => 'error',
      );
    };

    is $stderr,
      qq{[Sentry] WARNING: Sentry::Integration::MojoLog: level "warn" is no } .
        qq{severity (debug info warning error fatal), recording none\n};
  };

  it 'calls a callback once, only if the message is logged' => sub {
    return pass 'no callbacks before Mojolicious 8.17' if !$HAS_CALLBACKS;
    my $calls = 0;
    my $log = new_log(level => 'info');
    $log->debug(sub {
      $calls++;
      'details';
    });
    $log->error(sub {
      $calls++;
      ('lazy', 'failure');
    });

    is_deeply [$calls, $output, events(), breadcrumbs()],
      [
        1,
        "error lazy failure\n",
        [message_event(error => 'lazy failure')],
        [crumb(error => 'lazy failure')],
      ];
  };

  it 'reports an exception the message carries' => sub {
    my $log = new_log;
    eval { Fixture::MojoLog::dies() };
    my $boom = "boom at $INC{'Fixture/MojoLog.pm'} line 8.";
    $log->error("Request failed: $@");

    is_deeply events(), [
      {
        message_event(error => "Request failed: $boom")->%*,
        exception => [
          {
            type => 'Error',
            value => 'boom',
            mechanism => { type => 'auto.log.mojo_log', handled => json_true },
          },
        ],
      },
    ];
  };

  # Only perl's messages naming a place are distinct enough
  it 'takes no text ending like an exception for it' => sub {
    my $log = new_log;
    eval { die "timeout\n" };
    Sentry::SDK->capture_exception($@);
    $log->error("connect timeout\n");

    is_deeply [events()->[-1], scalar $transport->events->@*],
      [message_event(error => 'connect timeout'), 2];
  };

  it 'reports no exception captured before' => sub {
    my $log = new_log;
    eval { die "boom\n" };
    Sentry::SDK->capture_exception($@);
    $log->error($@);
    $log->error(Mojo::Exception->new($@));

    is_deeply [scalar $transport->events->@*, breadcrumbs()],
      [1, [crumb(error => 'boom'), crumb(error => 'boom')]];
  };

  it 'records nothing it logs while recording' => sub {
    my $log = new_log;
    init(sdk => {
      before_send => sub ($event, $) {
        $log->error('in hook');
        $event;
      },
    });
    $log->error('failed');

    is_deeply [events(), breadcrumbs()],
      [[message_event(error => 'failed')], [crumb(error => 'failed')]];
  };

  it 'sends Sentry logs from logs_level on, with enable_logs only' => sub {
    new_log->error('not sent');
    my $without = integration_logs($transport);
    init(sdk => { enable_logs => ['MojoLog'] }, logs_level => 'warning');
    my $log = new_log(level => 'debug');
    $log->info('below');
    $log->warn('slow', 'request');
    $log->error('failed');

    is_deeply [$without, integration_logs($transport)],
      [
        [],
        [
          [warn => 'slow request', 'main', 'auto.log.mojo_log'],
          [error => 'failed', 'main', 'auto.log.mojo_log'],
        ],
      ];
  };

  # Spec: telemetry/logs/#auto-emitted-logs (an opt-in per integration)
  it 'sends no Sentry logs if enable_logs names other integrations' => sub {
    init(sdk => { enable_logs => ['Log4perl'] }, logs_level => 'info');
    new_log(level => 'debug')->error('failed');

    is_deeply integration_logs($transport), [];
  };

  # Of a subclass, e.g. of an application, the base integration's name
  it 'sends Sentry logs of a subclass named like its base' => sub {
    my sub wants_logs($enable_logs) {
      my $integration = My::MojoLog->new(
        level => undef,
        event_level => undef,
        logs_level => 'info',
      );
      Sentry::SDK->init({
        transport => Sentry::Transport::Memory->new,
        default_integrations => 0,
        integrations => [$integration],
        enable_logs => $enable_logs,
      });
      return $integration->wants('info');
    }

    is_deeply [wants_logs(['MojoLog']), wants_logs(['Log4perl'])], [!!1, !!0];
  };

  it 'scrubs credentials in messages, breadcrumbs and Sentry logs' => sub {
    init(sdk => { enable_logs => ['MojoLog'] }, logs_level => 'info');
    my $log = new_log(level => 'debug');
    $log->info('fetching', 'https://jane:pw@example.com/?token=t');
    $log->error('failed with Bearer abc123');
    my $event = decode_json(encode_json($transport->events->[0]));

    is_deeply
      [summary($event), $event->{breadcrumbs}, integration_logs($transport)],
      [
        message_event(error => 'failed with Bearer [Filtered]'),
        {
          values => [
            crumb(info => 'fetching https://example.com/?token=[Filtered]'),
          ],
        },
        [
          [
            info => 'fetching https://example.com/?token=[Filtered]',
            'main',
            'auto.log.mojo_log',
          ],
          [
            error => 'failed with Bearer [Filtered]',
            'main',
            'auto.log.mojo_log',
          ],
        ],
      ];
  };

  # What it collects is scrubbed when collected, whatever the event scrubber
  it 'scrubs credentials in Sentry logs without event scrubber' => sub {
    init(
      sdk => { enable_logs => ['MojoLog'], event_scrubber => 0 },
      logs_level => 'info',
    );
    new_log(level => 'debug')->info(
      'fetching',
      'https://jane:pw@example.com/?token=t',
    );

    is_deeply integration_logs($transport), [
      [
        info => 'fetching https://example.com/?token=[Filtered]',
        'main',
        'auto.log.mojo_log',
      ],
    ];
  };

  it 'records nothing if not enabled' => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, default_integrations => 0 });
    new_log->error('failed');

    is_deeply [events(), breadcrumbs(), $output], [[], [], "error failed\n"];
  };
};

describe 'Sentry::Integration::MojoLog in a Mojolicious application' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $transport = Sentry::Transport::Memory->new;
  };

  my $app = sub {
    my $app = Mojolicious->new;
    $app->log(new_log);
    $app->plugin(SentrySDK => {
      transport => $transport,
      integrations => [
        Sentry::Integration::MojoLog->new(event_level => 'error'),
      ],
    });
    my $r = $app->routes;
    $r->get('/string' => sub { die "string failed\n" });
    $r->get('/object' => sub { Mojo::Exception->throw("object failed\n") });
    $r->get('/reply' => sub ($c) { $c->reply->exception("replied failure\n") });
    $r->get('/logs' => sub ($c) {
      $c->app->log->error('logged');
      $c->render(text => 'ok');
    });
    return Test::Mojo->new($app);
  };

  for my $case (
  # Mojolicious wraps exceptions of actions in a Mojo::Exception, and
  # logs the string given to reply->exception in a new one
  ['string', 'Error', 'string failed'], ['reply', 'Error', 'replied failure'], [
    'object',
    'Mojo::Exception',
    'object failed',
  ]) {
    my ($path, $type, $value) = $case->@*;

    it "does not report exceptions of the $path route again" => sub {
      $app->()->get_ok("/$path")->status_is(500);

      is_deeply events(), [
        {
          level => 'error',
          exception => [
            {
              type => $type,
              value => $value,
              mechanism => {
                type => 'auto.http.mojolicious',
                handled => json_false,
              },
            },
          ],
        },
      ];
    };
  }

  it 'records what the application logs in the request' => sub {
    $app->()->get_ok('/logs')->status_is(200);

    is_deeply events(), [message_event(error => 'logged', 'main')];
  };
};

runtests;
