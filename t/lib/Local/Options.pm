package Local::Options;
use Sentry::Internal::Base;

use Sentry::Internal::Client::Cores ();
use Exporter 'import';
use Scalar::Util  qw(refaddr);
use Sentry::Scope ();
our @EXPORT_OK = qw(with_options unset_options);

# Sentry::Options holds every option it knows, undef if unset. Listed here
# rather than taken from Sentry::Options, so that the tests notice an option
# added or lost by accident.
sub unset_options () {
  return
    map { ($_ => undef) }
    qw(_metadata attach_stacktrace background_sender before_breadcrumb before_send
    capture_failed_requests failed_request_status_codes failed_request_targets
    propagate_traceparent
    before_send_feedback before_send_log before_send_metric before_send_span ca_certs debug default_integrations denylist disabled_integrations dist
    dsn enable_logs environment event_scrubber functions_to_trace http_proxy http_timeout https_proxy ignore_errors
    ignore_spans in_app_exclude in_app_include include_source_context
    integrations max_attachment_size max_breadcrumbs max_request_body_size
    max_value_length normalize_depth normalize_max_breadth org_id pii_denylist project_root
    record_sql_params release sample_rate send_client_reports send_default_pii send_in_tests
    server_name shutdown_timeout source_context_exclude strict_trace_continuation
    trace_propagation_targets traces_sample_rate traces_sampler transport
    transport_compression_level transport_queue_size trust_incoming_sampling);
}

# A client keeps its options: one with others is a new client, with the
# transport and the integrations the test set up. It replaces the given
# one as the global scope's client.
sub with_options ($client, %changes) {
  my $changed = ref($client)->new(
    transport    => Sentry::Internal::Client::Cores->of($client)->transport,
    integrations =>
      Sentry::Internal::Client::Cores->of($client)->integrations,
    options => { $client->get_options->%*, %changes },
  );
  my $global  = Sentry::Scope->get_global_scope;
  my $current = $global->client;
  $global->set_client($changed)
    if $current && refaddr($current) == refaddr($client);
  return $changed;
}

1;
