#!/usr/bin/perl
# Job that asks the backend for a shipment, which redirects it to the
# carrier's tracking service: an outside host, not among the
# trace_propagation_targets, so the trace headers stay with the backend.
# Prints what the carrier got.
use v5.36;

use HTTP::Tiny;
use Sentry::SDK;

Sentry::SDK->init({
  traces_sample_rate => 1,
  trace_propagation_targets => ['backend'],
});
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};
Sentry::SDK->set_attributes({ e2e_run => $ENV{E2E_RUN} }) if $ENV{E2E_RUN};

my $root = Sentry::SDK->start_span({
  name => 'shipment-sync',
  attributes => { 'sentry.op' => 'task' },
});
my $response = HTTP::Tiny->new(timeout => 5)->get(
  'http://backend:5000/shipments/4',
  { headers => { 'X-E2E-Run' => $ENV{E2E_RUN} // '' } },
);
$root->set_status($response->{success} ? 'ok' : 'error');
$root->end;
print $response->{content};
exit !$response->{success};
