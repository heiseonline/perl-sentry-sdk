#!/usr/bin/perl
# Job sending transactions in bursts to the rate-limiting proxy: the first
# is refused with a rate limit, a burst follows once the next health check
# is due, and another once the limit has passed
use v5.36;
use Time::HiRes qw(sleep time);

use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });

my $started = time;
sub burst ($count) {
  for (1 .. $count) {
    my $transaction = Sentry::SDK->start_transaction({ name => 'burst', op => 'task' });
    $transaction->finish;
  }
}

burst(1);
sleep $started + 10.5 - time;    # the next health check is due
burst(40);
sleep $started + 13 - time;      # the rate limit has passed
burst(20);
