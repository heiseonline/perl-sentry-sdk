#!/usr/bin/perl
# Job on a host without PadWalker (the test hides it): its error has the
# stack trace as elsewhere, only without local variables
use v5.36;

use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};
Sentry::SDK->set_transaction_name('price-export');

export_prices('/srv/missing/prices.csv', [qw(BOOK-1 CD-2)]);

sub export_prices ($file, $skus) {
  open my $fh, '>', $file or die "price export: cannot write $file: $!\n";
  say {$fh} $_ for @$skus;
}
