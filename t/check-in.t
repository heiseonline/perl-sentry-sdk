use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Scopes  qw(fresh_scopes);
use Sentry::JSON   qw(decode_json encode_json);
use Sentry::Logger qw(logger);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Test::Ids;
use Sentry::Transport::Memory;

my $transport;

# Item type and payload of each envelope, as JSON gets them
sub sent () {
  return [
    map { [
      map { [$_->type, decode_json(encode_json($_->payload))] } $_->items->@*
    ] } $transport->envelopes->@*
  ];
}

sub check_in (%payload) {
  return [[
    check_in => {
      monitor_slug => 'nightly',
      environment  => 'production',
      release      => 'app@1.0',
      contexts     => { trace => { trace_id => Sentry::Scope->trace_id } },
      %payload,
    }
  ]];
}

# What the callback returns, and the reason of the warning naming the
# line of the caller
sub warns_at ($cb, $line = (caller)[2]) {
  logger->_last_reported({});
  my $result;
  my $stderr = stderr_of { $result = $cb->() };
  return [$result,
    $stderr =~ s/\A\[Sentry\] WARNING: Not sending the check-in: //r
      =~ s/ at \Q${\ __FILE__}\E line $line\.\n\z//r];
}

describe 'Cron monitoring' => sub {
  before each => sub {
    fresh_scopes();
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      transport             => $transport,
      release               => 'app@1.0',
      auto_session_tracking => 0,
    });
  };

  describe 'capture_check_in' => sub {
    it 'sends a check-in and returns its id' => sub {
      my $id = Sentry::SDK->capture_check_in(
        { monitor_slug => 'nightly', status => 'in_progress' });

      is_deeply sent, [check_in(check_in_id => $id, status => 'in_progress')];
    };

    it 'sends the given id, duration and monitor configuration' => sub {
      my $id = Sentry::SDK->capture_check_in(
        {
          monitor_slug => 'nightly',
          status       => 'ok',
          check_in_id  => '83A7C03E-D0A0-4E1B-97E2-E3B18D38F244',
          duration     => '10.5',
        },
        {
          schedule       => { type => 'crontab', value => '0 2 * * *' },
          checkin_margin => '5',
          max_runtime    => 30,
          failure_issue_threshold => 2,
          recovery_threshold      => 3,
          timezone                => 'Europe/Berlin',
          owner                   => 'team:backend',
        }
      );

      is_deeply [$id, sent->[0]],
        [
          '83a7c03ed0a04e1b97e2e3b18d38f244',
          check_in(
            check_in_id    => '83a7c03ed0a04e1b97e2e3b18d38f244',
            status         => 'ok',
            duration       => 10.5,
            monitor_config => {
              schedule       => { type => 'crontab', value => '0 2 * * *' },
              checkin_margin => 5,
              max_runtime    => 30,
              failure_issue_threshold => 2,
              recovery_threshold      => 3,
              timezone                => 'Europe/Berlin',
              owner                   => 'team:backend',
            },
          )
        ];
    };

    it 'takes an interval as schedule' => sub {
      Sentry::SDK->capture_check_in(
        { monitor_slug => 'nightly', status => 'error' },
        { schedule     => { type => 'interval', value => '2', unit => 'hour' } }
      );

      is_deeply sent->[0][0][1]{monitor_config},
        { schedule => { type => 'interval', value => 2, unit => 'hour' } };
    };

    it 'is sent in an envelope of its own, without hooks' => sub {
      Sentry::SDK->init({
        transport             => $transport,
        auto_session_tracking => 0,
        before_send           => sub {undef},
      });
      Sentry::SDK->capture_check_in(
        { monitor_slug => 'nightly', status => 'ok' });

      is_deeply [map { $_->headers } $transport->envelopes->@*],
        [{
          sdk => { name => 'sentry.perl', version => "$Sentry::SDK::VERSION" },
          trace => (Sentry::Scope->trace_propagation)[1],
        }];
    };

# https://develop.sentry.dev/sdk/foundations/trace-propagation/#default-propagation
    it 'carries the dynamic sampling context of its trace' => sub {
      Sentry::SDK->init({
        transport             => $transport,
        dsn                   => 'https://key@sentry.example/42',
        release               => 'app@1.0',
        auto_session_tracking => 0,
      });
      Sentry::SDK->continue_trace(
        {
          'sentry-trace' => ['a' x 32 . '-' . 'b' x 16 . '-1'],
          baggage        => [
            'sentry-trace_id=' . 'a' x 32,
            'sentry-public_key=key,sentry-sample_rate=0.5,sentry-sampled=true',
            'sentry-sample_rand=0.25'
          ],
        },
        sub ($) {
          Sentry::SDK->capture_check_in(
            { monitor_slug => 'nightly', status => 'ok' });
        }
      );

      is_deeply $transport->envelopes->[0]->headers->{trace},
        {
          trace_id    => 'a' x 32,
          public_key  => 'key',
          sample_rate => '0.5',
          sampled     => 'true',
          sample_rand => '0.25',
        };
    };

    it 'carries the trace it starts without incoming one' => sub {
      Sentry::SDK->init({
        transport             => $transport,
        dsn                   => 'https://key@sentry.example/42',
        release               => 'app@1.0',
        environment           => 'production',
        auto_session_tracking => 0,
      });
      Sentry::SDK->capture_check_in(
        { monitor_slug => 'nightly', status => 'ok' });

      is_deeply $transport->envelopes->[0]->headers->{trace},
        (Sentry::Scope->trace_propagation)[1];
    };

    it 'is not sent without client' => sub {
      Sentry::SDK->init({ dsn => '' });

      is_deeply [
        Sentry::SDK->capture_check_in(
          { monitor_slug => 'nightly', status => 'ok' }
        ),
        $transport->envelopes
        ],
        [undef, []];
    };

    describe 'warns, naming the caller, and sends nothing on' => sub {
      my %cases = (
        'no hash' => [['nightly'], 'capture_check_in takes a hash reference'],
        'a trace id' => [
          [{ monitor_slug => 'a', status => 'ok', trace_id => 'f' x 32 }],
          'trace_id is set by the SDK'
        ],
        'two monitor configurations' => [
          [
            { monitor_slug => 'a', status => 'ok', monitor_config => {} },
            { schedule     => { type => 'crontab', value => '* * * * *' } }
          ],
          'monitor_config is given twice'
        ],
        'minutes that are no integer' => [
          [
            { monitor_slug => 'a', status => 'ok' },
            {
              schedule    => { type => 'crontab', value => '* * * * *' },
              max_runtime => 1.5
            }
          ],
          'monitor_config max_runtime is a positive integer (minutes or'
            . ' check-ins)'
        ],
        'no slug' =>
          [[{ status => 'ok' }], 'A check-in needs a monitor_slug'],
        'an unknown status' => [
          [{ monitor_slug => 'a', status => 'done' }],
          "Invalid check-in status 'done': one of in_progress, ok, error"
        ],
        'an invalid id' => [
          [{ monitor_slug => 'a', status => 'ok', check_in_id => 'x' }],
          "Invalid check_in_id 'x': not a UUID"
        ],
        'a negative duration' => [
          [{ monitor_slug => 'a', status => 'ok', duration => -1 }],
          'The duration of a check-in is a number of seconds'
        ],
        'an infinite duration' => [
          [{ monitor_slug => 'a', status => 'ok', duration => 'inf' }],
          'The duration of a check-in is a number of seconds'
        ],
        'an infinite duration as number' => [
          [{ monitor_slug => 'a', status => 'ok', duration => 9**9**9 }],
          'The duration of a check-in is a number of seconds'
        ],
        'unknown arguments' => [
          [{ monitor_slug => 'a', status => 'ok', slug => 'a' }],
          'Unknown check-in arguments: slug'
        ],
        'no schedule' => [
          [{ monitor_slug => 'a', status => 'ok' }, { timezone => 'UTC' }],
          'monitor_config needs a schedule'
        ],
        'an interval without unit' => [
          [
            { monitor_slug => 'a', status => 'ok' },
            { schedule     => { type => 'interval', value => 1 } }
          ],
          'The unit of an interval schedule is one of year, month, week, day,'
            . ' hour, minute'
        ],
        'an interval of 0' => [
          [
            { monitor_slug => 'a', status => 'ok' },
            { schedule => { type => 'interval', value => 0, unit => 'day' } }
          ],
          'An interval schedule needs a positive integer value'
        ],
        'unknown configuration' => [
          [
            { monitor_slug => 'a', status => 'ok' },
            {
              schedule => { type => 'crontab', value => '* * * * *' },
              margin   => 5
            }
          ],
          'Unknown monitor_config keys: margin'
        ],
      );

      for my $case (sort keys %cases) {
        it $case => sub {
          my ($args, $message) = $cases{$case}->@*;
          is_deeply [
            warns_at(sub { Sentry::SDK->capture_check_in($args->@*) }), sent
            ],
            [[undef, $message], []];
        };
      }
    };
  };

  describe 'monitor' => sub {
    my $config = { schedule => { type => 'crontab', value => '0 2 * * *' } };
    my $clock;

    before each =>
      sub { $clock = Sentry::Test::Clock->freeze(1_767_225_600) };
    after each => sub { $clock->unfreeze };

    my $check_ins = sub () {
      return [map { $_->[0][1] } sent->@*];
    };

    it 'checks in before and after the code it runs' => sub {
      my $ids = Sentry::Test::Ids->sequential;
      my @result
        = Sentry::SDK->monitor('nightly', sub { $clock->advance(1.5); (1, 2) },
          $config);
      my $scalar = Sentry::SDK->monitor('nightly', sub {3});
      my ($first, $second)
        = map { Sentry::Test::Ids->check_in_id($_) } 1 .. 2;

      is_deeply [\@result, $scalar, sent],
        [
          [1, 2],
          3,
          [
            check_in(
              check_in_id    => $first,
              status         => 'in_progress',
              monitor_config => $config
            ),
            check_in(check_in_id => $first,  status => 'ok', duration => 1.5),
            check_in(check_in_id => $second, status => 'in_progress'),
            check_in(check_in_id => $second, status => 'ok', duration => 0),
          ]
        ];
    };

    # As without the SDK
    it 'shows the code the $@ of its caller and leaves the code\'s' => sub {
      local $@ = "earlier\n";
      my $seen = Sentry::SDK->monitor(
        'nightly',
        sub {
          my $seen = $@;
          eval { die "own\n" };
          $seen;
        }
      );

      is_deeply [$seen, $@], ["earlier\n", "own\n"];
    };

    it 'checks in an error and rethrows it' => sub {
      my $error = bless {}, 'My::Error';
      my $died  = eval {
        Sentry::SDK->monitor('nightly',
          sub { $clock->advance(0.5); die $error });
        1;
      } ? undef : $@;

      is_deeply [
        $died == $error,
        [map { [$_->@{qw(status duration)}] } $check_ins->()->@*]
        ],
        [!!1, [['in_progress', undef], ['error', 0.5]]];
    };

    it 'checks in an error when the code exits with an error status' => sub {
      my $statuses = sub ($status) {
        my $program = <<~"PERL";
          use Sentry::SDK;
          use Sentry::Transport::Memory;
          my \$transport = Sentry::Transport::Memory->new;
          Sentry::SDK->init({ transport => \$transport });
          END {
            Sentry::SDK->flush;
            print join ' ', map { \$_->payload->{status} }
              map { \$_->items->\@* } \$transport->envelopes->\@*;
          }
          Sentry::SDK->monitor('nightly', sub { exit $status });
          PERL
        my ($lib) = $INC{'Sentry/SDK.pm'} =~ m{\A(.*)/Sentry/SDK\.pm\z};
        open my $child, '-|', $^X, "-I$lib", '-e', $program or die $!;
        my $output = join '', <$child>;
        close $child;
        return [$output, $? >> 8];
      };

      is_deeply [$statuses->(3), $statuses->(0)],
        [['in_progress error', 3], ['in_progress ok', 0]];
    };

    it 'runs the code without check-ins if they are invalid' => sub {
      my $ran;
      my $job    = sub { $ran = 1 };
      my $line   = __LINE__ + 2;
      my $warned = warns_at(
        sub { Sentry::SDK->monitor('nightly', $job, { timezone => 'UTC' }) },
        $line
      );

      is_deeply [$warned, $ran, sent],
        [[1, 'monitor_config needs a schedule'], 1, []];
    };

    it 'dies without code to run' => sub {
      my $line = __LINE__ + 1;
      eval { Sentry::SDK->monitor('nightly', 'run') };

      is_deeply [$@, sent],
        ["monitor needs a code reference at ${\ __FILE__} line $line.\n", []];
    };

    # Setting the system's time while the code runs must not change it
    it 'checks in with the duration of the code' => sub {
      Sentry::SDK->monitor('nightly',
        sub { $clock->advance(0.2)->set_wall_clock(1_767_225_600 - 3600) });

      is sent->[1][0][1]{duration}, 0.2;
    };
  };
};

runtests;
