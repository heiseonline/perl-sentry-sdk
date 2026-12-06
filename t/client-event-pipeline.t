use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Mock    qw(stub);
use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::Client::EventPipeline;
use Sentry::JSON qw(true);
use Sentry::Logger;
use Sentry::Scope;
use Sentry::Transport::Memory;

describe 'Sentry::Client::EventPipeline' => sub {
  my $transport;
  my $client;

  before each => sub {
    $transport = Mock::Sentry::Transport::HTTP->new;
    $client    = Sentry::Client->new(
      transport => $transport,
      _options  => { default_integrations => 0 }
    );
  };

  # What is sent, the log (with debug) and the client reports
  my $outcome = sub ($capture) {
    my $logger = Sentry::Logger::logger;
    my $active = $logger->active_contexts;
    $logger->set_debug(1);
    my $stderr = stderr_of { $capture->() };
    $logger->active_contexts($active);
    return [
      scalar $transport->events_sent->@*, $stderr,
      $transport->discarded_events
    ];
  };

  # https://develop.sentry.dev/sdk/foundations/client/#event-pipeline
  it 'has the steps of errors and messages in their order' => sub {
    is_deeply [Sentry::Client::EventPipeline->steps('event')],
      [qw(defaults attach_stacktrace capture_context attachments scope
        error_processors event_processors integrations global_processors
        ignore_errors normalize scrub before_send grouping session
        sample_rate send)];
  };

  it 'has the steps of feedback, which is neither filtered nor sampled' =>
    sub {
      is_deeply [Sentry::Client::EventPipeline->steps('feedback')],
      [qw(defaults capture_context attachments scope event_processors
        integrations global_processors normalize scrub before_send_feedback
        validate send)];
    };

  it 'names the step dropping an event in the debug log' => sub {
    $client = Sentry::Client->new(
      transport => $transport,
      _options  => { default_integrations => 0, sample_rate => 0 }
    );

    is_deeply $outcome->(sub { $client->capture_message('sampled out') }),
      [
        0,
        "[Sentry] Event discarded by sample_rate\n",
        [{ reason => 'sample_rate', category => 'error', quantity => 1 }]
      ];
  };

  it 'drops data that is no event as invalid' => sub {
    is_deeply $outcome->(sub { $client->capture_event('no event') }),
      [
        0,
        "[Sentry] ERROR: Dropping the event: it is no hash\n",
        [{ reason => 'invalid', category => 'error', quantity => 1 }]
      ];
  };

  # https://develop.sentry.dev/sdk/telemetry/traces/dynamic-sampling-context/:
  # the envelope header, no field of the event
  it 'sends the dynamic sampling context of the scope in the header only' =>
    sub {
      my $memory = Sentry::Transport::Memory->new;
      my $seen;
      $client = Sentry::Client->new(
        transport => $memory,
        _options  => {
          default_integrations => 0,
          release              => '1.0',
          before_send          => sub ($event, $) { $seen = $event; $event },
        }
      );
      my $scope = Sentry::Scope->new(client => $client);
      $client->capture_message('linked', undef, undef, $scope);
      my ($envelope) = $memory->envelopes->@*;
      my $trace = $scope->propagation_context;

      is_deeply [
        $envelope->headers->{trace}, $memory->events->[0]{contexts}{trace},
        $seen->{contexts}{trace}
      ],
      [
        $scope->dynamic_sampling_context,
        ({
          trace_id => $trace->trace_id->to_string,
          span_id  => $trace->span_id->to_string
        }) x 2
      ];
    };

  # Its synthetic exception carries a stack trace, not what was thrown
  it 'does not take a message with attach_stacktrace for an error' => sub {
    $client = Sentry::Client->new(
      transport => $transport,
      _options  => {
        default_integrations => 0,
        attach_stacktrace    => 1,
        ignore_errors        => [qr/low stock/],
      }
    );
    my $scope = Sentry::Scope->new(client => $client);
    my @processed;
    $scope->add_error_processor(
      sub ($event, $) { push @processed, 1; $event });

    $client->capture_message('low stock', undef, undef, $scope);

    is_deeply [
      scalar $transport->events_sent->@*,
      $transport->events_sent->[0]{exception}{values}[0]{mechanism},
      \@processed
      ],
      [1, { type => 'generic', handled => true, synthetic => true }, []];
  };

  it 'counts a step that dies as failure of the SDK, naming it' => sub {
    stub('Sentry::Client::EventPipeline',
      '_step_grouping', sub { die "broken\n" });

    is_deeply $outcome->(sub { $client->capture_message('x') }),
      [
        0,
        "[Sentry] ERROR: grouping failed, dropping the event: broken\n",
        [{ reason => 'internal_sdk_error', category => 'error', quantity => 1 }]
      ];
  };

  it 'counts a step dropping what it never should as failure of the SDK' =>
    sub {
      stub('Sentry::Client::EventPipeline', '_step_grouping', sub {undef});

      is_deeply $outcome->(sub { $client->capture_message('x') }),
      [
        0,
        "[Sentry] Event discarded by grouping\n"
        . "[Sentry] ERROR: grouping dropped the event, which it never should\n",
        [{ reason => 'internal_sdk_error', category => 'error', quantity => 1 }]
      ];
    };
};

runtests;
