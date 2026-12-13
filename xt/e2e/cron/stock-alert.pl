#!/usr/bin/perl
# Job that warns of low stock with a message, attach_stacktrace on: the
# message carries the stack of where it was captured
use v5.36;

use Sentry::SDK;

Sentry::SDK->init({ attach_stacktrace => 1 });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};
Sentry::SDK->set_attributes({ e2e_run => $ENV{E2E_RUN} }) if $ENV{E2E_RUN};
Sentry::SDK->set_transaction_name('stock-alert');

check_stock('BOOK-1', 2);

sub check_stock($sku, $quantity) {
  Sentry::SDK->capture_message("stock of $sku low: $quantity left", 'warning')
    if $quantity < 5;
}
