# PSGI application under Twiggy, which serves requests at the same time in
# one process: what the callbacks of a request set, capture and measure
# must stay in its root span, whichever request runs the loop then, and
# its calls must continue its trace
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use AnyEvent;
use AnyEvent::HTTP;
use Plack::Builder;
use Sentry::SDK;

# Twiggy has no handler for TERM, the signal of systemd and docker stop,
# which would end perl without END blocks: the SDK sends what it keeps
# at exit. our: a "my" variable is gone once Plack has loaded the file
our $stop = AE::signal TERM => sub { exit };

# Waiter n reserves at the backend after (5 - n) / 5 seconds, the later
# requests first, and answers once the backend has
sub wait_for($n, $run, $respond) {
  my $span = Sentry::SDK->start_span({
    name => "wait $n",
    attributes => { 'sentry.op' => 'function' },
    active => !!0,
  });
  my $timer;
  $timer = AE::timer 0.2 * (5 - $n), 0, sub {
    undef $timer;
    Sentry::SDK->set_tag(woken => $n);
    Sentry::SDK->set_attributes({ woken => $n });
    http_get "http://backend:5000/reservations/$n",
      headers => { 'X-E2E-Run' => $run },
      sub ($body, $headers) {
        $span->end;
        Sentry::SDK->capture_exception("waiter $n gave up\n") if $n == 3;
        $respond->([
          200,
          ['Content-Type' => 'text/plain'],
          ["waiter $n: $headers->{Status}"],
        ]);
      };
  };
  return;
}

my $app = sub ($env) {
  Sentry::SDK->set_tag(e2e_run => $env->{HTTP_X_E2E_RUN})
    if $env->{HTTP_X_E2E_RUN};
  Sentry::SDK->set_attributes({ e2e_run => $env->{HTTP_X_E2E_RUN} })
    if $env->{HTTP_X_E2E_RUN};
  my ($n) = $env->{PATH_INFO} =~ m{\A/waits/([1-4])\z} or
    return [404, ['Content-Type' => 'text/plain'], ['not found']];
  Sentry::SDK->set_tag(waiter => $n);
  Sentry::SDK->set_attributes({ waiter => $n });
  return sub ($respond) {
    wait_for($n, $env->{HTTP_X_E2E_RUN} // '', $respond);
  };
};

builder {
  enable 'SentrySDK', traces_sample_rate => 1;
  $app;
};
