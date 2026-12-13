use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Clock;

describe 'Sentry::Internal::Clock' => sub {
  it 'converts between seconds and milliseconds' => sub {
    is_deeply
      [
        Sentry::Internal::Clock::milliseconds(1.5),
        Sentry::Internal::Clock::seconds_of_milliseconds(1500),
        Sentry::Internal::Clock::seconds_of_milliseconds(1),
      ],
      [1500, 1.5, 0.001];
  };
};

runtests;
