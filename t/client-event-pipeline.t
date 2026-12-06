use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Mock    qw(stub);
use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::Client::EventPipeline;
use Sentry::Logger;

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
    is_deeply [Sentry::Client::EventPipeline->steps('error')],
      [qw(defaults attach_stacktrace serialize_stacktraces capture_context
        attachments scope error_processors event_processors integrations
        global_processors ignore_errors normalize scrub before_send tags
        grouping session sample_rate send)];
  };

  it 'has the steps of feedback, which is neither filtered nor sampled' =>
    sub {
      is_deeply [Sentry::Client::EventPipeline->steps('feedback')],
      [qw(defaults capture_context attachments scope event_processors
        integrations global_processors normalize scrub before_send_feedback
        validate tags send)];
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

  it 'counts a step that dies as failure of the SDK, naming it' => sub {
    stub('Sentry::Client::EventPipeline',
      '_step_tags', sub { die "broken\n" });

    is_deeply $outcome->(sub { $client->capture_message('x') }),
      [
        0,
        "[Sentry] ERROR: tags failed, dropping the event: broken\n",
        [{ reason => 'internal_sdk_error', category => 'error', quantity => 1 }]
      ];
  };

  it 'counts a step dropping what it never should as failure of the SDK' =>
    sub {
      stub('Sentry::Client::EventPipeline', '_step_tags', sub {undef});

      is_deeply $outcome->(sub { $client->capture_message('x') }),
      [
        0,
        "[Sentry] Event discarded by tags\n"
        . "[Sentry] ERROR: tags dropped the event, which it never should\n",
        [{ reason => 'internal_sdk_error', category => 'error', quantity => 1 }]
      ];
    };
};

runtests;
