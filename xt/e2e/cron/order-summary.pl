#!/usr/bin/perl
# Job as cron runs it: counts the orders through DBIx::Class and
# mails the summary from a forked child with Net::SMTP. A transaction of
# its own, checked in as the monitor "order-summary".
use strict;
use warnings;
use lib '/app/lib';

use Net::SMTP;
use My::Shop::Schema;
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};
Sentry::SDK->set_attributes({ e2e_run => $ENV{E2E_RUN} }) if $ENV{E2E_RUN};

Sentry::SDK->monitor(
  'order-summary',
  sub {
    my $root = Sentry::SDK->start_span({
      name => 'order-summary',
      attributes => { 'sentry.op' => 'task' },
    });
    my $orders = My::Shop::Schema->connect_shop->resultset('Order');
    my $summary = sprintf "%d orders, %.2f in total\n",
      $orders->count,
      $orders->get_column('total')->sum // 0;

    my $pid = fork // die "fork: $!\n";
    if (!$pid) {
      my $smtp = Net::SMTP->new('mail', Port => 1025, Timeout => 5) or
        die "smtp: $@\n";
      $smtp->mail('shop@example.com');
      $smtp->to('team@example.com');
      $smtp->data("Subject: Order summary\n\n$summary");
      $smtp->quit;
      exit 0;
    }
    waitpid $pid, 0;
    die "mail failed\n" if $?;
    $root->end;
  },
  {
    schedule => { type => 'crontab', value => '0 2 1 1 *' },
    checkin_margin => 5,
    max_runtime => 10,
  },
);
