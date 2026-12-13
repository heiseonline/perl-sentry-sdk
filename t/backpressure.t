use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Fork qw(in_child);
use Local::IncomingTrace qw(HEAD_PUBLIC_KEY);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Client::Backpressure;
use Sentry::SDK;
use Sentry::Test::Clock;
use Sentry::Internal::Tracing::PropagationContext;

# A transport whose health the test decides, counting the checks
package Local::GaugedTransport {
  use Sentry::Internal::Base 'Sentry::Transport::Memory';

  has healthy => (is => 'rw', default => 1);
  has checks => (is => 'rw', default => 0);

  sub is_healthy($self) {
    $self->checks($self->checks + 1);
    die "gauge broken\n" if $self->healthy eq 'dies';
    return $self->healthy;
  }
}

# The factors asked for at the given seconds after the first, with the
# transport healthy as given at each
sub factors($backpressure, @healthy_at) {
  my $clock = Sentry::Test::Clock->freeze(1_000_000);
  return [
    map {
      my ($seconds, $healthy) = $_->@*;
      $clock->advance($seconds - $clock->monotonic);
      $backpressure->transport->healthy($healthy);
      $backpressure->downsample_factor;
    } @healthy_at,
  ];
}

sub init(%options) {
  my $transport = Local::GaugedTransport->new;
  Sentry::SDK->init({
    transport => $transport,
    traces_sample_rate => 1,
    %options,
  });
  return $transport;
}

# Frozen by check_always: each root span starts an interval of the health
# check (10 seconds) after the one before
my $Clock;

# Checks the health with every root span
sub check_always() {
  $Clock //= Sentry::Test::Clock->freeze(1_000_000);
  return;
}

sub start(%options) {
  $Clock->advance(10) if $Clock;
  return Sentry::SDK->start_span({
    name => 'job',
    parent_span => undef,
    active => !!0,
    %options,
  });
}

# [sampled, sample_rate] of a root span of a trace with this sample_rand
sub sampling($sample_rand, %context) {
  my $span = start(
    propagation_context => Sentry::Internal::Tracing::PropagationContext->new(
      sample_rand => $sample_rand,
      %context,
    ),
  );
  $span->end;
  return [$span->sampled, $span->sample_rate];
}

describe 'Backpressure handling' => sub {
  after each => sub {
    undef $Clock;
    Sentry::SDK->init({});
  };

  describe 'Sentry::Internal::Client::Backpressure' => sub {
    my $backpressure;

    before each => sub {
      $backpressure = Sentry::Internal::Client::Backpressure->new(
        transport => Local::GaugedTransport->new,
      );
    };

    it 'checks at first, then at most every 10 seconds' => sub {
      my $factors = factors(
        $backpressure,
        map { [$_, 0] } 0, 5, 10, 15, 19.9, 20,
      );

      is_deeply [$factors, $backpressure->transport->checks],
        [[1, 1, 2, 2, 2, 3], 3];
    };

    it 'raises the factor by one per negative check, up to 10' => sub {
      is_deeply factors($backpressure, map { [10 * $_, 0] } 0 .. 12), [
        1 .. 10,
        10,
        10,
        10,
      ];
    };

    it 'resets the factor with the first positive check' => sub {
      is_deeply
        factors($backpressure, [0, 0], [10, 0], [20, 0], [30, 1], [40, 0]),
        [1, 2, 3, 0, 1];
    };

    it 'takes a transport that fails to tell as healthy' => sub {
      my $factors;
      my $stderr = stderr_of {
        $factors = factors($backpressure, [0, 0], [10, 0], [20, 'dies']);
      };

      is_deeply
        [
          $factors,
          $stderr =~ /(Checking the transport's health failed: gauge broken)/,
        ],
        [[1, 2, 0], "Checking the transport's health failed: gauge broken"];
    };

    it 'starts afresh in a forked child' => sub {
      my $clock = Sentry::Test::Clock->freeze(1_000_000);
      $backpressure->transport->healthy(0);
      my @parent = map {
        $clock->advance(10);
        $backpressure->downsample_factor;
      } 1 .. 2;
      my @child = in_child(sub {
        map {
          $clock->advance(10);
          $backpressure->downsample_factor;
        } 1 .. 2;
      });

      is_deeply [\@parent, \@child, $backpressure->downsample_factor],
        [[1, 2], [1, 2], 2];
    };

    # Setting the system's time back must not stop the checks for that long
    it 'checks by the monotonic clock' => sub {
      my $clock = Sentry::Test::Clock->freeze(1_000_000);
      $backpressure->transport->healthy(0);
      my @factors = ($backpressure->downsample_factor);
      $clock->set_wall_clock(1_000_000 - 3600)->advance(10);

      is_deeply [@factors, $backpressure->downsample_factor], [1, 2];
    };
  };

  describe 'sampling traces' => sub {
    it 'divides the sample rate by 2 per factor' => sub {
      my $transport = init(traces_sample_rate => 0.8);
      check_always();
      $transport->healthy(0);

      my @sampling = map { sampling(0.3) } 1 .. 3;

      is_deeply \@sampling, [[!!1, 0.4], [!!0, 0.2], [!!0, 0.1]];
    };

    it 'samples as configured again once the transport is healthy' => sub {
      my $transport = init();
      check_always();
      $transport->healthy(0);
      my $limited = sampling(0.7);
      $transport->healthy(1);

      is_deeply [$limited, sampling(0.7)], [[!!0, 0.5], [!!1, 1]];
    };

    it 'counts what only backpressure dropped as backpressure' => sub {
      my $transport = init(traces_sample_rate => 0.5);
      check_always();
      $transport->healthy(0);

      sampling(0.3); # kept by 0.5, not by 0.25
      sampling(0.9); # kept by neither

      is_deeply $transport->discarded_events, [
        { reason => 'backpressure', category => 'span', quantity => 1 },
        { reason => 'sample_rate', category => 'span', quantity => 1 },
      ];
    };

    it 'lowers the rate traces_sampler returns' => sub {
      my $transport = init(traces_sampler => sub { 0.6 });
      check_always();
      $transport->healthy(0);

      is_deeply [map { sampling(0.1, parent_sampled => 1) } 1 .. 2],
        [[!!1, 0.3], [!!1, 0.15]];
    };

    # https://develop.sentry.dev/sdk/foundations/trace-propagation/#propagated-random-value:
    # incoming decisions are fully inherited; backpressure halves the rate
    # of the random sampling only
    it 'leaves an inherited decision alone' => sub {
      my $transport = init(traces_sample_rate => 0.5);
      check_always();
      $transport->healthy(0);

      is_deeply [map { sampling(0.9, parent_sampled => $_) } 1, 0, 1],
        [[!!1, 1], [!!0, 0], [!!1, 1]];
    };

    # Returning default_sample_rate decides as without traces_sampler
    it 'leaves an inherited decision of traces_sampler alone' => sub {
      my $transport = init(
        traces_sample_rate => 0.5,
        traces_sampler => sub ($context) { $context->{default_sample_rate} },
      );
      check_always();
      $transport->healthy(0);

      is_deeply [map { sampling(0.9, parent_sampled => $_) } 1, 0, 1],
        [[!!1, 1], [!!0, 0], [!!1, 1]];
    };

    it 'propagates an inherited decision unchanged, with or without its' .
      ' dynamic sampling context' => sub {
      my $transport = init();
      check_always();
      $transport->healthy(0);
      my $trace = ('a' x 32) . '-' . ('b' x 16) . '-1';
      my @propagated;
      for my $baggage (
        'sentry-trace_id=' .
          ('a' x 32) .
          ',sentry-public_key=' .
          HEAD_PUBLIC_KEY .
          ',sentry-sample_rate=0.5,sentry-sampled=true' .
          ',sentry-sample_rand=0.4',
        undef,
      ) {
        my $span = start(
          propagation_context => Sentry::Internal::Tracing::PropagationContext->from_incoming(
            sentry_trace => $trace,
            baggage => $baggage,
          )->value,
          active => !!1,
        );
        my $context = $span->dynamic_sampling_context(
          Sentry::Internal::Client::Cores->current,
        );
        push @propagated, [
          Sentry::SDK->get_traceparent =~ /-([01])\z/,
          $context->@{qw(sampled sample_rate)},
        ];
        $span->end;
      }

      is_deeply \@propagated, [[1, 'true', '0.5'], [1, 'true', '1']];
    };

    # The incoming rate stays where the incoming decision was followed
    it 'puts the lowered rate into an incoming dynamic sampling context' => sub {
      my @rates;
      for my $options (
        { traces_sample_rate => 1 },
        { traces_sampler => sub { 0.6 } },
      ) {
        my $transport = init($options->%*);
        check_always();
        $transport->healthy(0);
        my $span = start(
          propagation_context => Sentry::Internal::Tracing::PropagationContext->from_incoming(
            sentry_trace => ('a' x 32) . '-' . ('b' x 16) . '-1',
            baggage =>
              'sentry-trace_id=' .
              ('a' x 32) .
              ',sentry-public_key=' .
              HEAD_PUBLIC_KEY .
              ',sentry-sample_rate=1' .
              ',sentry-sample_rand=0.1',
          )->value,
        );
        push @rates,
          $span->dynamic_sampling_context(
            Sentry::Internal::Client::Cores->current,
          )->{sample_rate};
      }

      is_deeply \@rates, ['1', '0.3'];
    };

    it 'leaves the rate alone with enable_backpressure_handling off' => sub {
      my $transport = init(enable_backpressure_handling => 0);
      $transport->healthy(0);

      is_deeply
        [sampling(0.9), $transport->checks, $transport->discarded_events],
        [[!!1, 1], 0, []];
    };

    it 'checks nothing while tracing is disabled' => sub {
      my $transport = init(traces_sample_rate => undef);
      check_always();
      $transport->healthy(0);
      start() for 1 .. 2;

      is $transport->checks, 0;
    };
  };
};

runtests;
