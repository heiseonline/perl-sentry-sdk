use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::IntegrationLogs qw(integration_logs);
use Local::Match qw(anything hex_id is_matching string_matching timestamp);
use Local::Match qw(anything hex_id is_matching timestamp);
use Local::Recorded qw(breadcrumbs);

BEGIN {
  plan skip_all => 'Log::Log4perl is not installed' if !eval {
    require Log::Log4perl;
    1;
  };

  # Only possible before Log4perl is configured
  Log::Log4perl::Logger::create_custom_level('NOTICE', 'WARN');
}

use Fixture::Log4perlApp ();
use Local::Capture qw(capture);
use Log::Log4perl::Appender::TestBuffer;
use Sentry::Integration::Log4perl;
use Sentry::Integration::Logging;
use Sentry::Internal::JSON qw(decode_json encode_json json_false json_true);
use Sentry::SDK;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Sentry::Internal::Process ();

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

my $transport;

sub init(%options) {
  my $sdk_options = delete $options{sdk} // {};
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({
    $sdk_options->%*,
    transport => $transport,
    integrations => [
      Sentry::Integration::Log4perl->new(event_level => 'error', %options),
    ],
  });
  return;
}

# The application's configuration: what it writes goes to a buffer, in
# the layout of the option pattern
sub configure_log4perl($root_level = 'INFO', %more) {
  my $pattern = delete $more{pattern} // '%c %p %m%n';
  Log::Log4perl::Appender::TestBuffer->reset;
  Log::Log4perl->init(
    \(
      join "\n",
        "log4perl.rootLogger = $root_level, Buffer",
        'log4perl.appender.Buffer = Log::Log4perl::Appender::TestBuffer',
        'log4perl.appender.Buffer.layout = PatternLayout',
        "log4perl.appender.Buffer.layout.ConversionPattern = $pattern",
        map { "$_ = $more{$_}" } sort keys %more
    ),
  );
  return;
}

sub written() {
  my $buffer = Log::Log4perl::Appender::TestBuffer->by_name('Buffer');
  return $buffer ? $buffer->buffer : '';
}

sub events() {
  return [
    map {
      my $event = decode_json(encode_json($_));
      my %summary = map { ($_ => $event->{$_}) }
        grep { exists $event->{$_} }
        qw(level logger logentry extra);
      $summary{exception} = [
        map {
          +{ $_->%{qw(type value)}, mechanism => $_->{mechanism} }
        } $event->{exception}{values}->@*,
      ] if $event->{exception};
      \%summary;
    } $transport->events->@*,
  ];
}

# The message and the stack trace a call like logconfess wrote, which
# Log4perl writes a line at a time
sub written_trace() {
  my @lines = map { s/\A\S+ \w+ //r } split /\n/, written();
  my @message;
  push @message, shift @lines while @lines && $lines[0] !~ /\A\t/;
  return (join("\n", @message), [map { s/\A\t//r } @lines]);
}

# Calls $method of the logger from a sub of its own: the stack trace has a
# line for the caller
sub call_tracing($log, $method, $message = "by $method") {
  local $SIG{__WARN__} = sub {};
  eval {
    $log->$method($message);
    1;
  };
  return;
}

# A process of its own running $program, with a logger My.App ($log), the
# SDK and its default integrations: the messages and data of the
# breadcrumbs of the events it sent, and those still in the scope at its
# end
sub breadcrumbs_of_program($program) {
  my $preamble = <<'PERL';
use Log::Log4perl;
use Sentry::Internal::JSON qw(encode_json);
use Sentry::SDK;
use Sentry::Transport::Memory;
Log::Log4perl->init(\<<'CONF');
log4perl.rootLogger = INFO, Null
log4perl.appender.Null = Log::Log4perl::Appender::TestBuffer
log4perl.appender.Null.layout = SimpleLayout
CONF
my $transport = Sentry::Transport::Memory->new;
Sentry::SDK->init({ transport => $transport });
my $log = Log::Log4perl->get_logger('My::App');
sub summary ($crumbs) { [map { [$_->@{qw(message data)}] } $crumbs->@*] }
END {
  print encode_json({
    events => [map { summary(($_->{breadcrumbs} // { values => [] })->{values}) } $transport->events->@*],
    scope  => summary(Sentry::Scope->get_isolation_scope->breadcrumbs),
  });
}
#line 1
PERL
  my ($stdout) = capture {
    system $^X,
      (map { "-I$_" } grep { !ref } @INC),
      '-Mfeature=signatures',
      '-e',
      "$preamble$program";
  };
  return decode_json($stdout);
}

sub crumb($level, $message, $category = 'My.App') {
  return {
    timestamp => EPOCH,
    type => 'log',
    level => $level,
    category => $category,
    message => $message,
  };
}

sub message_event($level, $message, $logger = 'My.App') {
  return {
    level => $level,
    logger => $logger,
    logentry => { message => $message },
  };
}

describe 'Sentry::Integration::Log4perl' => sub {
  my $clock;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    Sentry::Internal::Process->reset_for_tests;
    init();
    configure_log4perl();
    Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
  };

  after each => sub { $clock->unfreeze };

  it 'records breadcrumbs from INFO and events from ERROR on' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    $log->debug('details');
    $log->info('started ', 'twice');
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

  # Spec: foundations/client/configuration/#log-context
  describe 'with context_tags' => sub {
    after each => sub { Log::Log4perl::MDC->remove };

    it 'tags events with the values of the MDC it names' => sub {
      init(sdk => { context_tags => [qw(request_id tenant absent)] });
      Log::Log4perl::MDC->put(request_id => 'abc-123');
      Log::Log4perl::MDC->put(tenant => 'acme');
      Log::Log4perl::MDC->put(user => 'jane');
      Sentry::Scope->with_isolation_scope(sub ($scope) {
        $scope->set_tags({ tenant => 'of the scope', shard => 2 });
        Log::Log4perl->get_logger('My::App')->error('failed');
        Sentry::SDK->capture_message('captured');
      });

      is_deeply [map { $_->{tags} } $transport->events->@*],
        [({ request_id => 'abc-123', tenant => 'acme', shard => 2 }) x 2];
    };

    it 'tags nothing without' => sub {
      Log::Log4perl::MDC->put(request_id => 'abc-123');
      Log::Log4perl->get_logger('My::App')->error('failed');

      is_deeply [map { $_->{tags} } $transport->events->@*], [undef];
    };
  };

  it 'sends no events by default' => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      transport => $transport,
      integrations => [Sentry::Integration::Log4perl->new],
    });
    Log::Log4perl->get_logger('My::App')->error('failed');

    is_deeply [events(), breadcrumbs()], [[], [crumb(error => 'failed')]];
  };

  # The exception is the event, captured by the die handler or a framework
  it 'records only a breadcrumb for messages it dies with' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    for my $method (qw(logdie logcroak logconfess error_die)) {
      eval {
        $log->$method("by $method");
        1;
      } and fail "$method must die";
    }

    # logcroak and logconfess add where they were called, logconfess the
    # stack as deep as the test runner calls
    my @stack = map { s/\A\t//r } written() =~ /^My\.App FATAL (\t.*)$/mg;
    is_matching [events(), breadcrumbs()],
      [
        [],
        [
          crumb(fatal => 'by logdie'),
          crumb(
            fatal => string_matching(qr/\Aby logcroak at \S+ line \d+\.\z/),
          ),
          {
            crumb(
              fatal => string_matching(qr/\Aby logconfess at \S+ line \d+\.\z/),
            )->%*,
            data => { stack => \@stack },
          },
          crumb(error => 'by error_die'),
        ],
      ];
  };

  # Log4perl logs logcarp, logcluck, logcroak and logconfess a line of the
  # stack trace at a time
  describe 'with calls adding a stack trace' => sub {
    it 'records each once, with the stack trace as data' => sub {
      my $log = Log::Log4perl->get_logger('My::App');
      my (@recorded, @expected);
      for my $method (qw(logcarp logcluck logcroak logconfess)) {
        init(event_level => 'warning');
        configure_log4perl();
        Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
        call_tracing($log, $method);

        my ($message, $stack) = written_trace();
        my $data = $stack->@* ? { stack => $stack } : undef;
        my ($severity, $event) =
          $method =~ /carp|cluck/ ? (warning => 1) : (fatal => 0); # it dies: the exception is the event
        push @recorded, [$method, events(), breadcrumbs()];
        push @expected, [
          $method,
          [
            $event
              ? {
                message_event($severity => $message)->%*,
                $data ? (extra => $data) : (),
              }
              : (),
          ],
          [{ crumb($severity => $message)->%*, $data ? (data => $data) : () }],
        ];
      }

      is_deeply \@recorded, \@expected;
    };

    it 'sends each as one Sentry log, with the stack trace' => sub {
      init(sdk => { enable_logs => ['Log4perl'], environment => 'test' });
      call_tracing(Log::Log4perl->get_logger('My::App'), 'logcluck');
      my ($message, $stack) = written_trace();
      Sentry::SDK->flush;

      is_matching $transport->logs, [
        {
          timestamp => timestamp(),
          trace_id => hex_id(32),
          level => 'warn',
          severity_number => 13,
          body => $message,
          attributes => {
            'code.stacktrace' => {
              type => 'string',
              value => join "\n", $stack->@*,
            },
            'logger.name' => { type => 'string', value => 'My.App' },
            'sentry.environment' => { type => 'string', value => 'test' },
            'sentry.is_localhost' => { type => 'boolean', value => json_false },
            'sentry.origin' => {
              type => 'string',
              value => 'auto.log.log4perl',
            },
            'sentry.sdk.name' => { type => 'string', value => 'sentry.perl' },
            'sentry.sdk.version' => { type => 'string', value => anything() },
            'server.address' => { type => 'string', value => anything() },
          },
        },
      ];
    };

    # The SDK collects the stack trace: scrubbed like the message, also
    # where the event has it as extra data, which is not scrubbed
    it 'scrubs credentials in the stack trace' => sub {
      init(event_level => 'warning', sdk => { enable_logs => ['Log4perl'] });
      configure_log4perl();
      call_tracing(
        Log::Log4perl->get_logger('My::App'),
        'logcluck',
        'Bearer abc123def',
      );
      my (undef, $stack) = written_trace();
      Sentry::SDK->flush;
      my @scrubbed = map { s/abc123def/[Filtered]/r } $stack->@*;

      is_deeply
        [
          events()->[0]{extra}{stack},
          $transport->logs->[0]{attributes}{'code.stacktrace'}{value},
        ],
        [\@scrubbed, join "\n", @scrubbed];
    };

    it 'keeps all lines of the message as message' => sub {
      my $log = Log::Log4perl->get_logger('My::App');
      call_tracing($log, 'logcluck', "first\nsecond");
      my ($message, $stack) = written_trace();

      is_deeply [$message =~ /\Afirst\nsecond at /, breadcrumbs()],
        [1, [{ crumb(warning => $message)->%*, data => { stack => $stack } }]];
    };

    # Handlers of die and warn run after the call has logged its lines
    it 'records what a warn handler logs as messages of their own' => sub {
      my $log = Log::Log4perl->get_logger('My::App');
      local $SIG{__WARN__} = sub {
        $log->warn('handled');
        $log->warn('twice');
      };
      $log->logcarp('careful');

      is_deeply [map { $_->{message} } breadcrumbs()->@*],
        [
          (split /\n/, written())[0] =~ s/\AMy\.App WARN //r,
          'handled',
          'twice',
        ];
    };

    it 'records easy mode as the methods' => sub {
      Log::Log4perl->import(':easy');
      eval { main::LOGCONFESS('gone') };
      my ($message, $stack) = written_trace();

      is_deeply breadcrumbs(), [
        { crumb(fatal => $message, 'main')->%*, data => { stack => $stack } },
      ];
    };

    it 'leaves the stack trace and the place the application writes' => sub {
      configure_log4perl('INFO', pattern => '%F{1}:%L %M | %m%n');
      eval { Fixture::Log4perlApp::calls_confessing() };
      my $file = $INC{'Fixture/Log4perlApp.pm'};

      is_deeply [(split /\n/, written())[0, 1], (split /\n/, $@)[0, 1]],
        [
          "Log4perlApp.pm:12 confessing | gone at $file line 12.",
          "Log4perlApp.pm:12 confessing | \tconfessing() called at $file line 14",
          "gone at $file line 12.",
          "\tconfessing() called at $file line 14",
        ];
    };

    # The die handler captures the exception before perl unwinds the call
    it 'records the call before it dies' => sub {
      my $recorded = breadcrumbs_of_program(<<'PERL');
sub confessing () { $log->logconfess('gone') }
confessing();
PERL
      my $crumb = [
        'gone at -e line 1.',
        { stack => ['main::confessing() called at -e line 2'] },
      ];

      is_deeply $recorded, { events => [[$crumb]], scope => [$crumb] };
    };

    it 'records the call when it exits' => sub {
      my $recorded = breadcrumbs_of_program(<<'PERL');
$Log::Log4perl::LOGDIE_MESSAGE_ON_STDERR = 0;    # :no_extra_logdie_message
sub confessing () { $log->logconfess('gone') }
confessing();
PERL

      is_deeply $recorded, {
        events => [],
        scope => [
          [
            'gone at -e line 2.',
            { stack => ['main::confessing() called at -e line 3'] },
          ],
        ],
      };
    };
  };

  it 'leaves what the application writes as it is' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    $log->info('started');
    $log->error('failed');

    is written(), "My.App INFO started\nMy.App ERROR failed\n";
  };

  it 'records only what the configuration lets the logger write' => sub {
    configure_log4perl('INFO', 'log4perl.logger.My.App' => 'ERROR');
    my $log = Log::Log4perl->get_logger('My::App');
    $log->warn('slow');
    $log->error('failed');
    Log::Log4perl->get_logger('Other')->warn('other');

    is_deeply breadcrumbs(), [
      crumb(error => 'failed'),
      crumb(warning => 'other', 'Other'),
    ];
  };

  # The SDK patches Log4perl once per process: a process of its own
  it 'records loggers configured before the first init' => sub {
    my $program = <<'PERL';
use Log::Log4perl;
Log::Log4perl->init(\<<'CONF');
log4perl.rootLogger = INFO, Null
log4perl.appender.Null = Log::Log4perl::Appender::TestBuffer
log4perl.appender.Null.layout = SimpleLayout
CONF
my $log = Log::Log4perl->get_logger('My::App');
require Sentry::Integration::Log4perl;
Local::EventsAtExit->init({
  integrations => [Sentry::Integration::Log4perl->new(event_level => 'error')]
});
$log->error('configured before');
PERL
    my ($stdout) = capture {
      system $^X,
        (map { "-I$_" } grep { !ref } @INC),
        '-MLocal::EventsAtExit=manual',
        '-e',
        $program;
    };

    is_deeply [map { decode_json($_)->{level} } split /\n/, $stdout], ['error'];
  };

  it 'takes the thresholds of its options' => sub {
    init(level => 'warning', event_level => undef);
    my $log = Log::Log4perl->get_logger('My::App');
    $log->info('started');
    $log->warn('slow');
    $log->fatal('gone');

    is_deeply [events(), breadcrumbs()],
      [[], [crumb(warning => 'slow'), crumb(fatal => 'gone')]];
  };

  it 'evaluates callbacks and filters once' => sub {
    my $calls = 0;
    my $log = Log::Log4perl->get_logger('My::App');
    $log->info(sub {
      $calls++;
      'lazy';
    });
    $log->info({
      filter => sub {
        $calls++;
        "filtered $_[0]";
      },
      value => 'x',
    });

    is_deeply [$calls, written(), breadcrumbs()],
      [
        2,
        "My.App INFO lazy\nMy.App INFO filtered x\n",
        [crumb(info => 'lazy'), crumb(info => 'filtered x')],
      ];
  };

  it 'records all ways of logging' => sub {
    Log::Log4perl->import(':easy');
    my $log = Log::Log4perl->get_logger('My::App');
    $log->log($Log::Log4perl::INFO, 'by log');
    eval { $log->logdie('by logdie') };
    main::INFO('by easy mode');

    is_deeply breadcrumbs(), [
      crumb(info => 'by log'),
      crumb(fatal => 'by logdie'),
      crumb(info => 'by easy mode', 'main'),
    ];
  };

  it 'reports an exception the message carries once' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    eval { die "boom\n" };
    $log->error('Request failed: ', $@);
    $log->error('Again: ', $@);

    is_deeply events(), [
      {
        message_event(error => 'Request failed: boom')->%*,
        exception => [
          {
            type => 'Error',
            value => 'boom',
            mechanism => { type => 'auto.log.log4perl', handled => json_true },
          },
        ],
      },
    ];
  };

  describe 'with ignored loggers' => sub {
    before each => sub {
      Sentry::Integration::Logging->ignore_logger('My.Noisy*');
    };
    after each => sub {
      Sentry::Integration::Logging->unignore_logger('My.Noisy*');
    };

    it 'records none of them' => sub {
      Log::Log4perl->get_logger('My::Noisy::Part')->error('noise');
      Log::Log4perl->get_logger('My::App')->error('kept');

      is_deeply [events(), breadcrumbs()],
        [[message_event(error => 'kept')], [crumb(error => 'kept')]];
    };
  };

  # Also of what Carp writes through Log4perl, e.g. logcluck's stack
  it 'leaves $! and $? as they are' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    my @after;
    local $SIG{__WARN__} = sub {}; # logcluck's own warning
    for my $method (qw(error logcluck)) {
      local ($!, $?) = (2, 512);
      $log->$method('cannot open');
      push @after, [$! + 0, $?];
    }

    is_deeply [\@after, scalar $transport->events->@*],
      [[[2, 512], [2, 512]], 1];
  };

  it 'records custom levels as the standard level below them' => sub {
    configure_log4perl();
    Log::Log4perl->get_logger('My::App')->notice('noticed');

    is_deeply breadcrumbs(), [crumb(info => 'noticed')];
  };

  it 'reports a thrown reference the message carries' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    eval { die { code => 42 } };
    $log->error($@);

    is_deeply [map { $_->{exception}[0]{type} } events()->@*], ['HASH'];
  };

  it 'sends Sentry logs from logs_level on, with enable_logs only' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    $log->error('not sent');
    my $without = integration_logs($transport);
    init(sdk => { enable_logs => ['Log4perl'] });
    configure_log4perl('DEBUG');
    $log->debug('below');
    $log->info('started');
    eval { $log->logdie('dying') };

    is_deeply [$without, integration_logs($transport)],
      [
        [],
        [
          [info => 'started', 'My.App', 'auto.log.log4perl'],
          [fatal => 'dying', 'My.App', 'auto.log.log4perl'],
        ],
      ];
  };

  # Spec: telemetry/logs/#auto-emitted-logs (an opt-in per integration)
  it 'sends no Sentry logs if enable_logs names other integrations' => sub {
    init(sdk => { enable_logs => ['MojoLog'] });
    configure_log4perl('DEBUG');
    Log::Log4perl->get_logger('My::App')->error('failed');

    is_deeply integration_logs($transport), [];
  };

  # A misspelt option would silently do nothing
  it 'dies on unknown options of record' => sub {
    my $integration = Sentry::Integration::Log4perl->new;
    eval {
      $integration->record(
        'My.App',
        'info',
        ['started'],
        '',
        breadcrumbs_only => 1,
      );
    };

    like $@, qr/\AUnknown options of record: breadcrumbs_only at /;
  };

  it 'records nothing if not enabled' => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, default_integrations => 0 });
    Log::Log4perl->get_logger('My::App')->error('failed');

    is_deeply [events(), breadcrumbs(), written()],
      [[], [], "My.App ERROR failed\n"];
  };
};

runtests;
