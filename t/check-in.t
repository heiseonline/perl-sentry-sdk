use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Scopes  qw(fresh_scopes);
use Sentry::JSON   qw(decode_json encode_json);
use Sentry::Logger qw(logger);
use Sentry::SDK;
use Sentry::Scope;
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
          sdk => { name => 'sentry.perl', version => "$Sentry::SDK::VERSION" }
        }];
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

    # The check-ins, with the duration of the last one checked apart
    my $check_ins = sub () {
      my @payloads = map { $_->[0][1] } sent->@*;
      my $duration = delete $payloads[-1]{duration};
      return [\@payloads, $duration >= 0 && $duration < 5];
    };

    it 'checks in before and after the code it runs' => sub {
      my @result = Sentry::SDK->monitor('nightly', sub { (1, 2) }, $config);
      my $scalar = Sentry::SDK->monitor('nightly', sub {3});
      my ($in_progress, $ok, undef, $ok_too) = map { $_->[0][1] } sent->@*;
      my $id = $in_progress->{check_in_id};
      delete $_->{duration} for $ok, $ok_too;

      is_deeply [\@result, $scalar, $in_progress, $ok, $ok_too->{status}],
        [
          [1, 2],
          3,
          check_in(
            check_in_id    => $id,
            status         => 'in_progress',
            monitor_config => $config
          )->[0][1],
          check_in(check_in_id => $id, status => 'ok')->[0][1],
          'ok'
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
        Sentry::SDK->monitor('nightly', sub { die $error });
        1;
      } ? undef : $@;
      my ($payloads, $timed) = $check_ins->()->@*;

      is_deeply [$died == $error, [map { $_->{status} } @$payloads], $timed],
        [1, ['in_progress', 'error'], 1];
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

    it 'checks in with the duration of the code' => sub {
      Sentry::SDK->monitor('nightly',
        sub { select undef, undef, undef, 0.2 });
      my $duration = sent->[1][0][1]{duration};

      ok $duration >= 0.2 && $duration < 5;
    };
  };
};

runtests;
