use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Severity;
use Sentry::Severity qw(:all);

describe 'Sentry::Internal::Severity' => sub {
  it 'is what the strings of Sentry::Severity say' => sub {
    is_deeply
      [
        map { Sentry::Internal::Severity->parse($_)->value }
          DEBUG,
          INFO,
          WARNING,
          ERROR,
          FATAL,
      ],
      [qw(debug info warning error fatal)];
  };

  it 'ranks the levels, the levels of logs alongside' => sub {
    my @levels = Sentry::Internal::Severity->all;
    is_deeply
      [
        map {
          my $level = $_;
          [$level->log_level => scalar grep { $level->reaches($_) } @levels];
        } @levels,
      ],
      [[debug => 1], [info => 2], [warn => 3], [error => 4], [fatal => 5]];
  };

  # https://develop.sentry.dev/sdk/telemetry/sessions/#error-counting
  it 'counts error and fatal as errors of sessions' => sub {
    is_deeply
      [map { $_->value } grep { $_->is_error } Sentry::Internal::Severity->all],
      [qw(error fatal)];
  };
};

runtests;
