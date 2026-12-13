use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture       qw(stderr_of);
use Local::Mock          qw(stub);
use Local::IncomingTrace qw(HEAD_PUBLIC_KEY);
use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::Internal::Client::EventPipeline;
use Sentry::Internal::JSON qw(true);
use Sentry::Internal::Logger;
use Sentry::Scope;
use Sentry::Internal::Tracing::PropagationContext;
use Sentry::Result;
use Sentry::Transport::Memory;

{

  package My::Integration::Dropping;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  sub install       ($self)                         { }
  sub process_event ($self, $event, $hint, $client) {undef}
}

describe 'Sentry::Internal::Client::EventPipeline' => sub {
  my $transport;
  my $client;

  before each => sub {
    $transport = Mock::Sentry::Transport::HTTP->new;
    $client    = Sentry::Client->new(
      transport => $transport,
      options   => { default_integrations => 0 }
    );
  };

  # What is sent, the log (with debug) and the client reports
  my $outcome = sub ($capture) {
    my $logger = Sentry::Internal::Logger::logger;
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
    is_deeply [Sentry::Internal::Client::EventPipeline->steps('event')],
      [qw(defaults attach_stacktrace capture_context attachments scope
        error_processors event_processors integrations global_processors
        ignore_errors normalize scrub before_send grouping session
        sample_rate send)];
  };

  it 'has the steps of feedback, which is neither filtered nor sampled' =>
    sub {
      is_deeply [Sentry::Internal::Client::EventPipeline->steps('feedback')],
      [qw(defaults capture_context attachments scope event_processors
        integrations global_processors normalize scrub before_send_feedback
        validate send)];
    };

  # The debug log names the step, the reason of the client reports and
  # what made the step drop it
  describe 'drops an event, naming the step and the reason' => sub {
    my $dropped = sub ($log, $reason) {
      return [
        0,
        "[Sentry] Event discarded by $log\n",
        [{ reason => $reason, category => 'error', quantity => 1 }]
      ];
    };
    my $client_with = sub (%options) {
      return Sentry::Client->new(
        transport => $transport,
        options   => { default_integrations => 0, %options }
      );
    };

    it 'by sample_rate' => sub {
      $client = $client_with->(sample_rate => 0);

      is_deeply $outcome->(sub { $client->capture_message('sampled out') }),
        $dropped->('sample_rate: sample_rate (rate 0)', 'sample_rate');
    };

    it 'by ignore_errors, as an event processor' => sub {
      $client = $client_with->(ignore_errors => ['My::Error']);

      is_deeply $outcome->(
        sub { $client->capture_exception(bless {}, 'My::Error') }),
        $dropped->(
          'ignore_errors: event_processor (matches My::Error)',
          'event_processor'
        );
    };

    it 'by an event processor of the scope' => sub {
      my $scope = Sentry::Scope->new(client => $client);
      $scope->add_event_processor(sub {undef});

      is_deeply $outcome->(
        sub { $client->capture_message('x', undef, undef, $scope) }),
        $dropped->(
          'event_processors: event_processor (An event processor)',
          'event_processor'
        );
    };

    it 'by an integration' => sub {
      $client
        = $client_with->(integrations => [My::Integration::Dropping->new]);

      is_deeply $outcome->(sub { $client->capture_message('x') }),
        $dropped->(
          'integrations: event_processor (My::Integration::Dropping)',
          'event_processor'
        );
    };

    it 'by before_send' => sub {
      $client = $client_with->(before_send => sub {undef});

      is_deeply $outcome->(sub { $client->capture_message('x') }),
        $dropped->('before_send: before_send', 'before_send');
    };
  };

  # A processor returns an event or undef, nothing else: one
  # value, as an empty list is none
  it 'counts a processor returning an empty list as callback error' => sub {
    my $scope = Sentry::Scope->new(client => $client);
    $scope->add_event_processor(sub {return});

    is_deeply $outcome->(
      sub { $client->capture_message('x', undef, undef, $scope) })->[2],
      [{ reason => 'callback_error', category => 'error', quantity => 1 }];
  };

  it 'drops feedback it cannot send as invalid, with a warning' => sub {
    is_deeply $outcome->(sub { $client->capture_feedback({ name => 'x' }) }),
      [
        0,
        "[Sentry] WARNING: Dropping feedback: it has no message\n"
        . "[Sentry] Event discarded by validate: invalid (it has no message)\n",
        [{ reason => 'invalid', category => 'feedback', quantity => 1 }]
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

  # Spec: foundations/trace-propagation/dynamic-sampling-context/:
  # the envelope header, no field of the event. The one the head of the
  # trace made is passed on as it is, also without trace_id.
  it 'sends the dynamic sampling context of the scope in the header only' =>
    sub {
      my $memory = Sentry::Transport::Memory->new;
      my @seen;
      $client = Sentry::Client->new(
        transport => $memory,
        options   => {
          default_integrations => 0,
          release              => '1.0',
          before_send          => sub ($event, $) {
            push @seen, { $event->{contexts}{trace}->%* };
            $event->{contexts}{trace} = { trace_id => 'f' x 32 }
            if $event->{message} eq 'relinked';
            return $event;
          },
        }
      );
      my $trace_id = 'a' x 32;
      my $scope    = Sentry::Scope->new(client => $client);
      $scope->set_propagation_context(
        Sentry::Internal::Tracing::PropagationContext->from_incoming(
          sentry_trace => "$trace_id-bbbbbbbbbbbbbbbb-1",
          baggage      => "sentry-trace_id=$trace_id,sentry-public_key="
          . HEAD_PUBLIC_KEY
          . ',sentry-sample_rate=0.5,sentry-sample_rand=0.250000'
          . ',sentry-release=head',
        )->value
      );
      $client->capture_message($_, undef, undef, $scope)
      for qw(linked relinked);
      my $span_id = $scope->propagation_context->span_id->to_string;

      is_deeply [
        [map { $_->headers->{trace} } $memory->envelopes->@*],
        [map { $_->{contexts}{trace} } $memory->events->@*],
        \@seen
      ],
      [
        [
          {
            trace_id    => $trace_id,
            public_key  => HEAD_PUBLIC_KEY,
            sample_rate => '0.5',
            sample_rand => '0.250000',
            release     => 'head'
          },
          {
            trace_id    => 'f' x 32,
            release     => '1.0',
            environment => 'production'
          },
        ],
        [
          {
            trace_id       => $trace_id,
            span_id        => $span_id,
            parent_span_id => 'b' x 16
          },
          { trace_id => 'f' x 32 },
        ],
        [
          ({
            trace_id       => $trace_id,
            span_id        => $span_id,
            parent_span_id => 'b' x 16
          }) x 2
        ],
      ];
    };

  # Its synthetic exception carries a stack trace, not what was thrown
  it 'does not take a message with attach_stacktrace for an error' => sub {
    $client = Sentry::Client->new(
      transport => $transport,
      options   => {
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
    stub('Sentry::Internal::Client::EventPipeline',
      'step_grouping', sub { die "broken\n" });

    is_deeply $outcome->(sub { $client->capture_message('x') }),
      [
        0,
        "[Sentry] ERROR: grouping failed, dropping the event: broken\n",
        [{ reason => 'internal_sdk_error', category => 'error', quantity => 1 }]
      ];
  };

  it 'counts a step returning no result as failure of the SDK' => sub {
    stub('Sentry::Internal::Client::EventPipeline',
      'step_grouping', sub ($self, $event, $) {$event});

    is_deeply $outcome->(sub { $client->capture_message('x') }),
      [
        0,
        "[Sentry] ERROR: grouping failed, dropping the event:"
        . " it returned no Sentry::Result\n",
        [{ reason => 'internal_sdk_error', category => 'error', quantity => 1 }]
      ];
  };

  it 'drops an event for the reason a step gives' => sub {
    stub('Sentry::Internal::Client::EventPipeline',
      'step_grouping',
      sub (@) { Sentry::Result->fail(ratelimit_backoff => 'test') });

    is_deeply $outcome->(sub { $client->capture_message('x') }),
      [
        0,
        "[Sentry] Event discarded by grouping: ratelimit_backoff (test)\n",
        [{ reason => 'ratelimit_backoff', category => 'error', quantity => 1 }]
      ];
  };
};

runtests;
