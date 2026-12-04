# A PSGI application under Starman whose transactions go through the SDK's
# sender process to the rate-limiting proxy
use strict;
use warnings;
use Plack::Builder;

builder {
  enable 'SentrySDK', traces_sample_rate => 1;
  sub { [200, ['Content-Type' => 'text/plain'], ["ok\n"]] };
};
