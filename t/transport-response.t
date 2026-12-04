use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Sentry::Transport::Response;
use Test::More;

subtest 'errors keep no credentials' => sub {
  my $response
    = Sentry::Transport::Response->new(error =>
      "Can't proxy https over https: /api/1/envelope/ via https://user:s3cret\@proxy.example.com:3128/;"
      . ' Invalid HTTP header field value (X-Sentry-Auth): Sentry sentry_key=key, sentry_secret=s3cret'
    );

  is $response->error,
    "Can't proxy https over https: /api/1/envelope/ via https://[Filtered]\@proxy.example.com:3128/;"
    . ' Invalid HTTP header field value (X-Sentry-Auth): Sentry sentry_key=key, sentry_secret=[Filtered]';
};

done_testing;
