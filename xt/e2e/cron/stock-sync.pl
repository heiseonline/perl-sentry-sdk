#!/usr/bin/perl
# Job whose supplier is down: dies uncaught, so its monitor
# "stock-sync" checks in as error and its run counts as crashed
use strict;
use warnings;

use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};
Sentry::SDK->set_attributes({ e2e_run => $ENV{E2E_RUN} }) if $ENV{E2E_RUN};

Sentry::SDK->set_transaction_name('stock-sync');
Sentry::SDK->monitor(
  'stock-sync',
  sub {
    sleep 1; # waiting for the supplier
    die "supplier unreachable\n";
  },
  {
    schedule => { type => 'crontab', value => '0 3 1 1 *' },
    checkin_margin => 5,
    max_runtime => 10,
  },
);
