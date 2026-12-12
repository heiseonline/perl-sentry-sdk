use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Fixture::CheckIn          ();
use Local::Capture            qw(stderr_of);
use Local::Scopes             qw(fresh_scopes);
use Local::IncomingTrace      qw(HEAD_PUBLIC_KEY);
use Sentry::Internal::JSON    qw(decode_json encode_json);
use Sentry::Internal::CheckIn ();
use Sentry::Internal::Logger  qw(logger);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Test::Ids;
use Sentry::Transport::Memory;
use Sentry::Internal::Process ();

my $transport;

# Where Fixture::CheckIn calls the SDK
my $FIXTURE = $INC{'Fixture/CheckIn.pm'};
use constant { CAPTURE_LINE => 10, MONITOR_LINE => 14 };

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

# What the callback returns, and the reason of the warning naming line
# $line of the fixture
sub warns_at ($line, $cb) {
  Sentry::Internal::Process->reset_for_tests;
  my $result;
  my $stderr = stderr_of { $result = $cb->() };
  return [$result,
    $stderr =~ s/\A\[Sentry\] WARNING: Not sending the check-in: //r
      =~ s/ at \Q$FIXTURE\E line $line\.\n\z//r];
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
      my $id = Sentry::SDK->capture_check_in({
        monitor_slug => 'nightly',
        status       => Sentry::Internal::CheckIn::IN_PROGRESS
      });

      is_deeply sent, [check_in(check_in_id => $id, status => 'in_progress')];
    };

    it 'sends the given id, duration and monitor configuration' => sub {
      my $id = Sentry::SDK->capture_check_in(
        {
          monitor_slug => 'nightly',
          status       => Sentry::Internal::CheckIn::OK,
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
        {
          monitor_slug => 'nightly',
          status       => Sentry::Internal::CheckIn::ERROR
        },
        { schedule => { type => 'interval', value => '2', unit => 'hour' } }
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
      Sentry::SDK->capture_check_in({
        monitor_slug => 'nightly', status => Sentry::Internal::CheckIn::OK });

      is_deeply [map { $_->headers } $transport->envelopes->@*],
        [{
          sdk => { name => 'sentry.perl', version => "$Sentry::SDK::VERSION" },
          trace => (Sentry::Scope->trace_propagation)[1],
        }];
    };

# https://develop.sentry.dev/sdk/foundations/trace-propagation/#default-propagation-no-tracing-config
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
            'sentry-public_key=' . HEAD_PUBLIC_KEY,
            'sentry-sample_rate=0.5,sentry-sampled=true',
            'sentry-sample_rand=0.25'
          ],
        },
        sub ($) {
          Sentry::SDK->capture_check_in({
            monitor_slug => 'nightly',
            status       => Sentry::Internal::CheckIn::OK
          });
        }
      );

      is_deeply $transport->envelopes->[0]->headers->{trace},
        {
          trace_id    => 'a' x 32,
          public_key  => HEAD_PUBLIC_KEY,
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
      Sentry::SDK->capture_check_in({
        monitor_slug => 'nightly', status => Sentry::Internal::CheckIn::OK });

      is_deeply $transport->envelopes->[0]->headers->{trace},
        (Sentry::Scope->trace_propagation)[1];
    };

    it 'is not sent without client' => sub {
      Sentry::SDK->init({ dsn => '' });

      is_deeply [
        Sentry::SDK->capture_check_in({
          monitor_slug => 'nightly',
          status       => Sentry::Internal::CheckIn::OK
        }),
        $transport->envelopes
        ],
        [undef, []];
    };

    describe 'warns, naming the caller, and sends nothing on' => sub {
      my %cases = (
        'no hash' => [['nightly'], 'capture_check_in takes a hash reference'],
        'a trace id' => [
          [{
            monitor_slug => 'a',
            status       => Sentry::Internal::CheckIn::OK,
            trace_id     => 'f' x 32
          }],
          'trace_id is set by the SDK'
        ],
        'two monitor configurations' => [
          [
            {
              monitor_slug   => 'a',
              status         => Sentry::Internal::CheckIn::OK,
              monitor_config => {}
            },
            { schedule => { type => 'crontab', value => '* * * * *' } }
          ],
          'monitor_config is given twice'
        ],
        'no slug' => [
          [{ status => Sentry::Internal::CheckIn::OK }],
          'A check-in needs a monitor_slug'
        ],
        'an unknown status, whatever the configuration' => [
          [{ monitor_slug => 'a', status => 'done' }, { margin => 1 }],
          "Invalid check-in status 'done': one of in_progress, ok, error"
        ],
        'an unknown status' => [
          [{ monitor_slug => 'a', status => 'done' }],
          "Invalid check-in status 'done': one of in_progress, ok, error"
        ],
        'an invalid id' => [
          [{
            monitor_slug => 'a',
            status       => Sentry::Internal::CheckIn::OK,
            check_in_id  => 'x'
          }],
          "Invalid check_in_id 'x': not a UUID"
        ],
        'a negative duration' => [
          [{
            monitor_slug => 'a',
            status       => Sentry::Internal::CheckIn::OK,
            duration     => -1
          }],
          'The duration of a check-in is a number of seconds'
        ],
        'an infinite duration' => [
          [{
            monitor_slug => 'a',
            status       => Sentry::Internal::CheckIn::OK,
            duration     => 'inf'
          }],
          'The duration of a check-in is a number of seconds'
        ],
        'an infinite duration as number' => [
          [{
            monitor_slug => 'a',
            status       => Sentry::Internal::CheckIn::OK,
            duration     => 9**9**9
          }],
          'The duration of a check-in is a number of seconds'
        ],
        'unknown arguments' => [
          [{
            monitor_slug => 'a',
            status       => Sentry::Internal::CheckIn::OK,
            slug         => 'a'
          }],
          'Unknown check-in arguments: slug'
        ],
      );

      for my $case (sort keys %cases) {
        it $case => sub {
          my ($args, $message) = $cases{$case}->@*;
          is_deeply [
            warns_at(
              CAPTURE_LINE,
              sub { Fixture::CheckIn::capture_check_in($args->@*) }
            ),
            sent
            ],
            [[undef, $message], []];
        };
      }
    };
  };

  # Spec: telemetry/check-ins/#monitor-configuration-payload:
  # numbers, which Sentry takes as whole minutes or check-ins. A mistake in
  # the configuration must not cost the check-in, which Sentry would report
  # as missed.
  describe 'sends the check-in with what is valid of the configuration' =>
    sub {
      my $crontab = { type => 'crontab', value => '* * * * *' };

      # The monitor_config sent, and the warnings, naming the caller
      my $sent_with = sub ($config) {
        Sentry::Internal::Process->reset_for_tests;
        my @check_in = (
          { monitor_slug => 'a', status => Sentry::Internal::CheckIn::OK },
          $config
        );
        my $id;
        my $stderr
        = stderr_of { $id = Fixture::CheckIn::capture_check_in(@check_in) };
        my $check_ins = sent;
        return [
          $check_ins->[0][0][1]{monitor_config},
          [
            map {
              s/\A\[Sentry\] WARNING: //r
              =~ s/ at \Q$FIXTURE\E line ${\ CAPTURE_LINE}\.\z//r
            } split /\n/,
            $stderr
          ],
          !!$id,
        ];
      };

      it 'sends numbers as whole numbers, rounding up fractions' => sub {
        is_deeply [
          $sent_with->({
            schedule => { type => 'interval', value => 1.5, unit => 'hour' },
            checkin_margin          => 2.0,
            max_runtime             => '0.25',
            failure_issue_threshold => '3',
            recovery_threshold      => 2.5,
          }),
        ],
        [[
          {
            schedule => { type => 'interval', value => 2, unit => 'hour' },
            checkin_margin          => 2,
            max_runtime             => 1,
            failure_issue_threshold => 3,
            recovery_threshold      => 3,
          },
          [
            'monitor_config: the interval 1.5 is rounded up to 2, Sentry takes whole numbers',
            'monitor_config: max_runtime 0.25 is rounded up to 1, Sentry takes whole numbers',
            'monitor_config: recovery_threshold 2.5 is rounded up to 3, Sentry takes whole numbers',
          ],
          !!1
        ]];
      };

      it 'leaves out invalid and unknown keys' => sub {
        is_deeply $sent_with->({
          schedule                => $crontab,
          checkin_margin          => 0,
          max_runtime             => 'long',
          failure_issue_threshold => -1,
          recovery_threshold      => [1],
          timezone                => {},
          owner                   => '',
          margin                  => 5,
        }),
        [
          { schedule => $crontab },
          [
            q{monitor_config: ignoring checkin_margin '0', no positive number},
            q{monitor_config: ignoring max_runtime 'long', no positive number},
            q{monitor_config: ignoring failure_issue_threshold '-1', no positive number},
            q{monitor_config: ignoring recovery_threshold an ARRAY reference,}
            . ' no positive number',
            q{monitor_config: ignoring timezone a HASH reference, no string},
            q{monitor_config: ignoring owner '', empty},
            'monitor_config: ignoring unknown keys margin',
          ],
          !!1
        ];
      };

      # Beyond 2**53, JSON would write it with an exponent, which Sentry
      # rejects with the check-in
      it 'leaves out numbers too large to send exactly' => sub {
        is_deeply $sent_with->({ schedule => $crontab, max_runtime => 1e20 }),
        [
          { schedule => $crontab },
          [q{monitor_config: ignoring max_runtime '1e+20', too large}], !!1
        ];
      };

      my %without = (
        'no hash'     => ['crontab', 'monitor_config is a hash reference'],
        'no schedule' =>
        [{ timezone => 'UTC' }, 'monitor_config needs a schedule'],
        'a schedule of another type' => [
          { schedule => { type => 'cron', value => '* * * * *' } },
          q{Invalid schedule type 'cron': crontab or interval}
        ],
        'a crontab schedule without value' => [
          { schedule => { type => 'crontab', value => ' ' } },
          'A crontab schedule needs a value, e.g. "0 * * * *"'
        ],
        'an interval without unit' => [
          { schedule => { type => 'interval', value => 1 } },
          'The unit of an interval schedule is one of year, month, week, day,'
          . ' hour, minute'
        ],
        'an interval of 0' => [
          { schedule => { type => 'interval', value => 0, unit => 'day' } },
          'An interval schedule needs a positive number as value'
        ],
        'an interval too long' => [
          { schedule => { type => 'interval', value => 1e20, unit => 'day' } },
          'the interval is too long'
        ],
        'unknown schedule keys' => [
          { schedule => { %$crontab, unit => 'day' } },
          'Unknown schedule keys: unit'
        ],
      );
      for my $case (sort keys %without) {
        it "sends no configuration with $case" => sub {
          my ($config, $reason) = $without{$case}->@*;

          is_deeply $sent_with->($config),
          [undef, ["Sending the check-in without monitor_config: $reason"],
            !!1];
        };
      }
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
      my $warned = warns_at(MONITOR_LINE,
        sub { Fixture::CheckIn::monitor('', $job, $config) });

      is_deeply [$warned, $ran, sent],
        [[1, 'A check-in needs a monitor_slug'], 1, []];
    };

    it 'dies without code to run' => sub {
      eval { Fixture::CheckIn::monitor('nightly', 'run') };

      is_deeply [$@, sent],
        [
          "monitor needs a code reference at $FIXTURE line ${\ MONITOR_LINE}.\n",
          []
        ];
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
