#!/usr/bin/perl
# Nightly job as cron runs it: counts yesterday's orders through DBIx::Class
# and mails the summary with Net::SMTP, as a transaction of its own
use strict;
use warnings;
use lib '/app/lib';

use Net::SMTP;
use My::Shop::Schema;
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};

# TODO: a check-in of the monitor "order-summary" once the SDK sends them

my $transaction = Sentry::SDK->start_transaction({ name => 'order-summary', op => 'task' });
Sentry::SDK->get_current_scope->set_span($transaction);
my $ok = eval {
  my $orders = My::Shop::Schema->connect_shop->resultset('Order');
  my $summary = sprintf "%d orders, %.2f in total\n", $orders->count,
    $orders->get_column('total')->sum // 0;

  my $smtp = Net::SMTP->new('mail', Port => 1025, Timeout => 5) or die "smtp: $@\n";
  $smtp->mail('shop@example.com');
  $smtp->to('team@example.com');
  $smtp->data("Subject: Order summary\n\n$summary");
  $smtp->quit;
  1;
};
my $error = $@;
$transaction->status($ok ? 'ok' : 'internal_error');
Sentry::SDK->capture_exception($error) if !$ok;
$transaction->finish;
exit($ok ? 0 : 1);
