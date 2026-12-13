use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::HttpTiny qw(is_internal_error);

describe 'Sentry::Internal::HttpTiny' => sub {
  it 'tells requests without response from responses' => sub {
    is_deeply
      [
        map { is_internal_error($_) }
          {
            status => 599,
            reason => 'Internal Exception',
            content => "Could not connect to 'sentry.example.com:443'\n",
          },
          { status => 599, reason => 'Network Connect Timeout Error' },
          { status => 502, reason => 'Bad Gateway' },
          {},
      ],
      [!!1, !!0, !!0, !!0];
  };
};

runtests;
