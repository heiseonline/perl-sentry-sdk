#!/usr/bin/perl
# Job that asks the backend for a shipment, which redirects it to the
# carrier's tracking service: an outside host, not among the
# trace_propagation_targets, so the trace headers stay with the backend.
# Prints what the carrier got.
use v5.36;

use HTTP::Tiny;
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1, trace_propagation_targets => ['backend'] });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};

my $transaction = Sentry::SDK->start_transaction({ name => 'shipment-sync', op => 'task' });
Sentry::SDK->get_current_scope->set_span($transaction);
my $response = HTTP::Tiny->new(timeout => 5)
  ->get('http://backend:5000/shipments/4', { headers => { 'X-E2E-Run' => $ENV{E2E_RUN} // '' } });
$transaction->status($response->{success} ? 'ok' : 'internal_error');
$transaction->finish;
print $response->{content};
exit !$response->{success};
