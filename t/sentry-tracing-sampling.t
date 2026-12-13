use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::Client;
use Sentry::Internal::Logger;
use Sentry::Internal::Tracing::PropagationContext;
use Sentry::Internal::Tracing::Sampling qw(decide_sampling);
use Sentry::Options;
use Sentry::Scope;
use Sentry::Transport::Memory;

# What stderr shows with debug on
sub with_debug_log ($code) {
  my $logger = Sentry::Internal::Logger::logger;
  my $active = $logger->active_contexts;
  $logger->set_debug(1);
  my $log = stderr_of { $code->() };
  $logger->active_contexts($active);
  return $log;
}

# https://develop.sentry.dev/sdk/telemetry/traces/#sampling: what decides,
# and what the trace sampled out counts as in the client reports
describe 'decide_sampling()' => sub {

  # The decision as a whole, with what it logs itself
  my $decided = sub (%given) {
    my $parent      = $given{parent_sampled};
    my $propagation = Sentry::Internal::Tracing::PropagationContext->new(
      sample_rand => $given{sample_rand} // 0.5,
      defined $parent ? (parent_sampled => $parent) : (),
    );
    my $decision;
    my $log = with_debug_log(sub {
      $decision = decide_sampling(
        Sentry::Options->new($given{options}),
        name                => $given{name} // 'GET /users',
        attributes          => {},
        propagation_context => $propagation,
        downsample_factor   => $given{downsample_factor} // 0,
      );
    });
    return {
      sampled         => $decision->sampled,
      cause           => $decision->cause->value,
      sample_rate     => $decision->sample_rate,
      sampling_method => $decision->sampling_method,
      discard_reason  => $decision->discard_reason,
      explanation     => $decision->explanation,
      log             => $log,
    };
  };
  my $expected = sub (%decision) {
    return {
      sample_rate     => undef,
      sampling_method => undef,
      discard_reason  => undef,
      log             => '',
      %decision
    };
  };

  it 'decides nothing while tracing is disabled' => sub {
    is_deeply $decided->(options => {}),
      $expected->(
        sampled     => !!0,
        cause       => 'tracing is disabled',
        explanation => 'tracing is disabled'
      );
  };

  it 'samples by traces_sample_rate' => sub {
    is_deeply $decided->(options => { traces_sample_rate => 0.75 }),
      $expected->(
        sampled         => !!1,
        cause           => 'traces_sample_rate',
        sample_rate     => 0.75,
        sampling_method => 'client_rate',
        explanation     => 'traces_sample_rate (rate 0.75)'
      );
  };

  it 'samples out by traces_sample_rate, as sample_rate' => sub {
    is_deeply $decided->(options => { traces_sample_rate => 0.25 }),
      $expected->(
        sampled         => !!0,
        cause           => 'traces_sample_rate',
        sample_rate     => 0.25,
        sampling_method => 'client_rate',
        discard_reason  => 'sample_rate',
        explanation     => 'traces_sample_rate (rate 0.25)'
      );
  };

  it 'samples out what only the rate lowered by backpressure drops' => sub {
    is_deeply $decided->(
      options           => { traces_sample_rate => 1 },
      downsample_factor => 1,
      sample_rand       => 0.75,
      ),
      $expected->(
        sampled         => !!0,
        cause           => 'backpressure',
        sample_rate     => 0.5,
        sampling_method => 'client_rate',
        discard_reason  => 'backpressure',
        explanation     => 'backpressure (rate 0.5)'
      );
  };

  it 'follows the incoming decision' => sub {
    is_deeply $decided->(options => { traces_sample_rate => 1 },
      parent_sampled => !!0),
      $expected->(
        sampled         => !!0,
        cause           => 'the incoming trace decided',
        sample_rate     => 0,
        sampling_method => 'inheritance',
        discard_reason  => 'sample_rate',
        explanation     => 'the incoming trace decided (rate 0)'
      );
  };

  it 'samples by traces_sampler' => sub {
    is_deeply $decided->(options => { traces_sampler => sub ($) {0.6} }),
      $expected->(
        sampled         => !!1,
        cause           => 'traces_sampler',
        sample_rate     => 0.6,
        sampling_method => 'client_sampler',
        explanation     => 'traces_sampler (rate 0.6)'
      );
  };

  it 'samples out if traces_sampler dies, as callback_error' => sub {
    is_deeply $decided->(
      options => { traces_sampler => sub ($) { die "broken\n" } }),
      $expected->(
        sampled         => !!0,
        cause           => 'traces_sampler failed',
        sample_rate     => 0,
        sampling_method => 'client_sampler',
        discard_reason  => 'callback_error',
        explanation     => 'traces_sampler failed (rate 0)',
        log => "[Sentry] ERROR: traces_sampler failed, not sampling: broken\n",
      );
  };

  it 'samples out if traces_sampler returns no rate, as sample_rate' => sub {
    is_deeply $decided->(options =>
        { traces_sampler => sub ($) {'all'}, traces_sample_rate => 0.5 }),
      $expected->(
        sampled         => !!0,
        cause           => 'traces_sampler returned no rate',
        sample_rate     => 0,
        sampling_method => 'client_sampler',
        discard_reason  => 'sample_rate',
        explanation     => 'traces_sampler returned no rate (rate 0)',
        log             =>
        "[Sentry] WARNING: traces_sampler returned no number from 0 to 1,"
        . " not sampling: 'all'\n",
      );
  };

  # As a sampler returning the default rate
  it 'decides as without traces_sampler if no rate is the default 0' => sub {
    is_deeply $decided->(
      options        => { traces_sampler => sub ($) {undef} },
      parent_sampled => !!0
      ),
      $expected->(
        sampled         => !!0,
        cause           => 'the incoming trace decided',
        sample_rate     => 0,
        sampling_method => 'inheritance',
        discard_reason  => 'sample_rate',
        explanation     => 'the incoming trace decided (rate 0)',
        log             => "[Sentry] WARNING: traces_sampler returned no number"
        . " from 0 to 1, not sampling: undef\n",
      );
  };

  it 'ignores health checks, which traces_sampler never sees' => sub {
    my $asked = 0;
    is_deeply [
      $decided->(
        options => { traces_sampler => sub ($) { $asked++; 1 } },
        name    => 'GET /health'
      ),
      $asked
      ],
      [
        $expected->(
          sampled        => !!0,
          cause          => 'health check',
          discard_reason => 'ignored',
          explanation    => 'health check'
        ),
        0
      ];
  };

  it 'ignores root spans matching ignore_spans' => sub {
    is_deeply $decided->(
      options => { traces_sample_rate => 1, ignore_spans => ['GET /users'] }),
      $expected->(
        sampled        => !!0,
        cause          => 'ignore_spans',
        discard_reason => 'ignored',
        explanation    => 'ignore_spans'
      );
  };

  it 'shares decisions, which never change, but those of traces_sampler' =>
    sub {
      my $same = sub (%options) {
        my $options   = Sentry::Options->new(\%options);
        my @decisions = map {
          decide_sampling(
            $options,
            name                => 'GET /users',
            propagation_context =>
            Sentry::Internal::Tracing::PropagationContext->new(
              sample_rand => 0.5
            ),
          )
        } 1, 2;
        return $decisions[0] == $decisions[1];
      };

      is_deeply [
        $same->(traces_sample_rate => 1),
        $same->(traces_sampler     => sub ($) {1})
      ],
      [!!1, !!0];
    };
};

# The client reports count the spans of a trace sampled out, the debug log
# says why
describe 'A root span sampled out' => sub {
  it 'logs the cause with debug and counts as its discard reason' => sub {
    my $transport = Sentry::Transport::Memory->new;
    my $client    = Sentry::Client->new(
      transport => $transport,
      options   => { default_integrations => 0, traces_sample_rate => 0 }
    );
    my $scope = Sentry::Scope->new(client => $client);
    my $log   = with_debug_log(sub {
      Sentry::Internal::Tracing::SpanStart::start($scope,
        { name => 'GET /users', parent_span => undef }, $client)->end;
    });
    $client->flush;

    is_deeply [[grep {/Not sampling/} split /\n/, $log],
      $transport->discarded_events],
      [
        ["[Tracing] Not sampling 'GET /users': traces_sample_rate (rate 0)"],
        [{ reason => 'sample_rate', category => 'span', quantity => 1 }]
      ];
  };
};

runtests;
