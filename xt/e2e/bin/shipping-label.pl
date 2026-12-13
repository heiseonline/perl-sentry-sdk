#!/usr/bin/perl
# Program the frontend runs with backticks: continues the trace of the
# request from SENTRY_TRACE and SENTRY_BAGGAGE, in a root span of its own
use v5.36;

use Sentry::SDK;

my ($order, $run) = @ARGV;
Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $run) if $run;
Sentry::SDK->set_attributes({ e2e_run => $run }) if $run;

my $root = Sentry::SDK->start_span({
  name => 'shipping-label',
  attributes => { 'sentry.op' => 'task' },
});
my $span = Sentry::SDK->start_span({
  name => 'render label',
  attributes => { 'sentry.op' => 'function' },
});
my $label = "SHIP order $order";
$span->end;
$root->end;
print "$label\n";
