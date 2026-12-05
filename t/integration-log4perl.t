use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::IntegrationLogs qw(integration_logs);
use Local::Match           qw(is_matching string_matching);
use Local::Recorded        qw(breadcrumbs);

BEGIN {
  plan skip_all => 'Log::Log4perl is not installed'
    if !eval { require Log::Log4perl; 1 };

  # Only possible before Log4perl is configured
  Log::Log4perl::Logger::create_custom_level('NOTICE', 'WARN');
}

use Local::Capture qw(capture);
use Log::Log4perl::Appender::TestBuffer;
use Sentry::Integration::Log4perl;
use Sentry::Integration::Logging;
use Sentry::JSON qw(decode_json encode_json true);
use Sentry::SDK;
use Sentry::Stacktrace::Registry;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

my $transport;

sub init (%options) {
  my $sdk_options = delete $options{sdk} // {};
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({
    $sdk_options->%*,
    transport    => $transport,
    integrations =>
      [Sentry::Integration::Log4perl->new(event_level => 'error', %options)],
  });
  return;
}

# The application's configuration: what it writes goes to a buffer
sub configure_log4perl ($root_level = 'INFO', %more) {
  Log::Log4perl::Appender::TestBuffer->reset;
  Log::Log4perl->init(\(
    join "\n",
    "log4perl.rootLogger = $root_level, Buffer",
    'log4perl.appender.Buffer = Log::Log4perl::Appender::TestBuffer',
    'log4perl.appender.Buffer.layout = PatternLayout',
    'log4perl.appender.Buffer.layout.ConversionPattern = %c %p %m%n',
    map {"$_ = $more{$_}"} sort keys %more
  ));
  return;
}

sub written () {
  my $buffer = Log::Log4perl::Appender::TestBuffer->by_name('Buffer');
  return $buffer ? $buffer->buffer : '';
}

sub events () {
  return [
    map {
      my $event   = decode_json(encode_json($_));
      my %summary = map { ($_ => $event->{$_}) }
        grep { exists $event->{$_} } qw(level logger logentry);
      $summary{exception}
        = [map { +{ $_->%{qw(type value)}, mechanism => $_->{mechanism} } }
          $event->{exception}{values}->@*]
        if $event->{exception};
      \%summary;
    } $transport->events->@*
  ];
}

sub crumb ($level, $message, $category = 'My.App') {
  return {
    timestamp => EPOCH,
    type      => 'log',
    level     => $level,
    category  => $category,
    message   => $message
  };
}

sub message_event ($level, $message, $logger = 'My.App') {
  return {
    level    => $level,
    logger   => $logger,
    logentry => { message => $message }
  };
}

describe 'Sentry::Integration::Log4perl' => sub {
  my $clock;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    Sentry::Stacktrace::Registry->clear;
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
          crumb(info    => 'started twice'),
          crumb(warning => 'slow'),
          crumb(error   => 'failed'),
          crumb(fatal   => 'gone'),
        ]
      ];
  };

  it 'sends no events by default, as sentry-python 3' => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      transport    => $transport,
      integrations => [Sentry::Integration::Log4perl->new],
    });
    Log::Log4perl->get_logger('My::App')->error('failed');

    is_deeply [events(), breadcrumbs()], [[], [crumb(error => 'failed')]];
  };

  # The exception is the event, captured by the die handler or a framework
  it 'records only a breadcrumb for messages it dies with' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    for my $method (qw(logdie logcroak logconfess error_die)) {
      eval { $log->$method("by $method"); 1 } and fail "$method must die";
    }

    # logcroak and logconfess add the stack, one line logged after the
    # other, as deep as the test runner calls
    my @written = map { [/\AMy\.App (\w+) (.*)\z/] } split /\n/, written();
    is_matching [events(), breadcrumbs(),
      [grep { !/\A\t/ } map { $_->[1] } @written]],
      [
        [],
        [map { crumb(lc $_->[0] => $_->[1]) } @written],
        [
          'by logdie',
          string_matching(qr/\Aby logcroak at \S+ line \d+\.\z/),
          string_matching(qr/\Aby logconfess at \S+ line \d+\.\z/),
          'by error_die'
        ]
      ];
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

    is_deeply breadcrumbs(),
      [crumb(error => 'failed'), crumb(warning => 'other', 'Other')];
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
Local::EventsAtExit->init({
  integrations => [Sentry::Integration::Log4perl->new(event_level => 'error')]
});
$log->error('configured before');
PERL
    my ($stdout) = capture {
      system $^X, (map {"-I$_"} grep { !ref } @INC),
        '-MLocal::EventsAtExit=manual', '-e', $program;
    };

    is_deeply [map { decode_json($_)->{level} } split /\n/, $stdout],
      ['error'];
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
    my $log   = Log::Log4perl->get_logger('My::App');
    $log->info(sub { $calls++; 'lazy' });
    $log->info({
      filter => sub { $calls++; "filtered $_[0]" }, value => 'x' });

    is_deeply [$calls, written(), breadcrumbs()],
      [
        2,
        "My.App INFO lazy\nMy.App INFO filtered x\n",
        [crumb(info => 'lazy'), crumb(info => 'filtered x')]
      ];
  };

  it 'records all ways of logging' => sub {
    Log::Log4perl->import(':easy');
    my $log = Log::Log4perl->get_logger('My::App');
    $log->log($Log::Log4perl::INFO, 'by log');
    eval { $log->logdie('by logdie') };
    main::INFO('by easy mode');

    is_deeply breadcrumbs(),
      [
        crumb(info  => 'by log'),
        crumb(fatal => 'by logdie'),
        crumb(info  => 'by easy mode', 'main'),
      ];
  };

  it 'reports an exception the message carries once' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    eval { die "boom\n" };
    $log->error('Request failed: ', $@);
    $log->error('Again: ',          $@);

    is_deeply events(),
      [{
        message_event(error => 'Request failed: boom')->%*,
        exception => [{
          type      => 'Error',
          value     => 'boom',
          mechanism => { type => 'logging', handled => true }
        }],
      }];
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

  it 'leaves $! and $? as they are' => sub {
    my $log = Log::Log4perl->get_logger('My::App');
    local ($!, $?) = (2, 512);
    $log->error('cannot open');

    is_deeply [$! +0, $?, scalar $transport->events->@*], [2, 512, 1];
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
    init(sdk => { enable_logs => 1 });
    configure_log4perl('DEBUG');
    $log->debug('below');
    $log->info('started');
    eval { $log->logdie('dying') };

    is_deeply [$without, integration_logs($transport)],
      [
        [],
        [
          [info  => 'started', 'My.App', 'auto.log.log4perl'],
          [fatal => 'dying',   'My.App', 'auto.log.log4perl'],
        ]
      ];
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
