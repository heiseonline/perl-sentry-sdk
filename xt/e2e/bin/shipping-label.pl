#!/usr/bin/perl
# Program the frontend runs with backticks: continues the trace of the
# request from SENTRY_TRACE and SENTRY_BAGGAGE, in a transaction of its own
use v5.36;

use Sentry::SDK;

my ($order, $run) = @ARGV;
Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $run) if $run;

my $transaction = Sentry::SDK->start_transaction({ name => 'shipping-label', op => 'task' });
Sentry::SDK->get_current_scope->set_span($transaction);
my $span = $transaction->start_child({ op => 'function', description => 'render label' });
my $label = "SHIP order $order";
$span->finish;
$transaction->finish;
print "$label\n";
