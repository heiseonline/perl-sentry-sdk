use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Sentry::Internal::Transport::Response;
use Test::More;

subtest 'errors keep no credentials' => sub {
  my $response = Sentry::Internal::Transport::Response->new(
    error =>
      "Can't proxy https over https: /api/1/envelope/ via https://user:s3cret\@proxy.example.com:3128/;" .
      ' Invalid HTTP header field value (X-Sentry-Auth): Sentry sentry_key=key, sentry_secret=s3cret',
  );

  is $response->error,
    "Can't proxy https over https: /api/1/envelope/ via https://[Filtered]\@proxy.example.com:3128/;" .
      ' Invalid HTTP header field value (X-Sentry-Auth): Sentry sentry_key=key, sentry_secret=[Filtered]';
};

subtest 'only failures without response are transient' => sub {
  is_deeply
    [
      map { Sentry::Internal::Transport::Response->new(%$_)->is_transient }
        { error => 'Connection refused', transient => !!1 },
        { error => 'Size of response body exceeds the maximum' },
        { status => 503, error => 'Service Unavailable', transient => !!1 },
    ],
    [!!1, !!0, !!0];
};

done_testing;
