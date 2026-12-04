use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use POSIX         ();
use Sentry::Client::Monitor;
use Sentry::SDK;
use Sentry::Tracing::PropagationContext;

# A transport whose health the test decides, counting the checks
package Local::GaugedTransport {
  use Sentry::Base 'Sentry::Transport::Memory';

  has healthy => 1;
  has checks  => 0;

  sub is_healthy ($self) {
    $self->checks($self->checks + 1);
    die "gauge broken\n" if $self->healthy eq 'dies';
    return $self->healthy;
  }
}

# The factors asked for at the given seconds after the first, with the
# transport healthy as given at each
sub factors ($monitor, @healthy_at) {
  my $start = 1000;
  return [
    map {
      my ($seconds, $healthy) = $_->@*;
      $monitor->transport->healthy($healthy);
      $monitor->downsample_factor($start + $seconds);
    } @healthy_at
  ];
}

sub init (%options) {
  my $transport = Local::GaugedTransport->new;
  Sentry::SDK->init({
    transport => $transport, traces_sample_rate => 1, %options, });
  return $transport;
}

# Checks the health with every transaction
sub check_always () {
  Sentry::SDK->get_client->_monitor->interval(0);
  return;
}

# [sampled, sample_rate] of a transaction of a trace with this sample_rand
sub sampling ($sample_rand, %context) {
  my $transaction = Sentry::SDK->start_transaction({
    name                => 'job',
    propagation_context => Sentry::Tracing::PropagationContext->new(
      sample_rand => $sample_rand,
      %context,
    ),
  });
  $transaction->finish;
  return [!!$transaction->sampled, $transaction->sample_rate];
}

describe 'Backpressure handling' => sub {
  after each => sub {
    Sentry::SDK->init({});
  };

  describe 'Sentry::Client::Monitor' => sub {
    my $monitor;

    before each => sub {
      $monitor = Sentry::Client::Monitor->new(
        transport => Local::GaugedTransport->new);
    };

    it 'checks at first, then at most every 10 seconds' => sub {
      my $factors = factors($monitor, map { [$_, 0] } 0, 5, 10, 15, 19.9, 20);

      is_deeply [$factors, $monitor->transport->checks],
        [[1, 1, 2, 2, 2, 3], 3];
    };

    it 'raises the factor by one per negative check, up to 10' => sub {
      is_deeply factors($monitor, map { [10 * $_, 0] } 0 .. 12),
        [1 .. 10, 10, 10, 10];
    };

    it 'resets the factor with the first positive check' => sub {
      is_deeply factors($monitor, [0, 0], [10, 0], [20, 0], [30, 1], [40, 0]),
        [1, 2, 3, 0, 1];
    };

    it 'takes a transport that fails to tell as healthy' => sub {
      my $stderr = capture_stderr {
        factors($monitor, [0, 0], [10, 0]);
        $monitor->transport->healthy('dies');
        $monitor->downsample_factor(1020);
      };

      is_deeply [
        $monitor->downsample_factor(1020),
        $stderr =~ /(Checking the transport's health failed: gauge broken)/
        ],
        [0, "Checking the transport's health failed: gauge broken"];
    };

    it 'starts afresh in a forked child' => sub {
      factors($monitor, [0, 0], [10, 0]);
      pipe my $reader, my $writer or die "pipe: $!";
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        close $reader;
        print {$writer} join ',', $monitor->downsample_factor(1015),
          $monitor->downsample_factor(1025);
        close $writer;
        POSIX::_exit(0);
      }
      close $writer;
      my $child = <$reader>;
      waitpid $pid, 0;

      is_deeply [$child, $monitor->downsample_factor(1015)], ['1,2', 2];
    };
  };

  describe 'sampling transactions' => sub {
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

      sampling(0.3);    # kept by 0.5, not by 0.25
      sampling(0.9);    # kept by neither

      is_deeply $transport->discarded_events,
        [
          { reason => 'backpressure', category => 'span', quantity => 1 },
          {
            reason   => 'backpressure',
            category => 'transaction',
            quantity => 1
          },
          { reason => 'sample_rate', category => 'span',        quantity => 1 },
          { reason => 'sample_rate', category => 'transaction', quantity => 1 },
        ];
    };

    it 'lowers the rate of a sampled incoming trace and of traces_sampler' =>
      sub {
        my @sampling;
        for my $options ({ traces_sample_rate => 0 },
          { traces_sampler => sub {0.6} }) {
          my $transport = init($options->%*);
          check_always();
          $transport->healthy(0);
          push @sampling, map { sampling(0.1, parent_sampled => 1) } 1 .. 2;
        }

        is_deeply \@sampling,
        [[!!1, 0.5], [!!1, 0.25], [!!1, 0.3], [!!1, 0.15]];
      };

    # As sentry-python: the incoming rate stays where the incoming decision
    # was followed
    it 'puts the lowered rate into an incoming dynamic sampling context' =>
      sub {
        my @rates;
        for my $options ({ traces_sample_rate => 1 },
          { traces_sampler => sub {0.6} }) {
          my $transport = init($options->%*);
          check_always();
          $transport->healthy(0);
          my $transaction = Sentry::SDK->start_transaction({
            name                => 'job',
            propagation_context =>
            Sentry::Tracing::PropagationContext->from_incoming(
              sentry_trace => ('a' x 32) . '-' . ('b' x 16) . '-1',
              baggage      => 'sentry-trace_id='
              . ('a' x 32)
              . ',sentry-sample_rate=1,sentry-sample_rand=0.1',
            ),
          });
          push @rates,
          $transaction->dynamic_sampling_context(Sentry::SDK->get_client)
          ->{sample_rate};
        }

        is_deeply \@rates, ['1', '0.3'];
      };

    it 'keeps a decision given to start_transaction' => sub {
      my $transport = init();
      check_always();
      $transport->healthy(0);
      sampling(0.1) for 1 .. 3;

      my $transaction = Sentry::SDK->start_transaction({ sampled => 1 });

      is_deeply [!!$transaction->sampled, $transaction->sample_rate],
        [!!1, 1];
    };

    it 'leaves the rate alone with enable_backpressure_handling off' => sub {
      my $transport = init(enable_backpressure_handling => 0);
      $transport->healthy(0);

      is_deeply [sampling(0.9), $transport->checks,
        $transport->discarded_events],
        [[!!1, 1], 0, []];
    };

    it 'checks nothing while tracing is disabled' => sub {
      my $transport = init(traces_sample_rate => undef);
      check_always();
      $transport->healthy(0);
      Sentry::SDK->start_transaction({ name => 'job' }) for 1 .. 2;

      is $transport->checks, 0;
    };
  };
};

runtests;
