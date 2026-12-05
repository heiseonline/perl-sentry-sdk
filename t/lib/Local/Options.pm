package Local::Options;
use Sentry::Base;

use Exporter 'import';
our @EXPORT_OK = qw(set_options unset_options);

# Sentry::Options holds every option it knows, undef if unset. Listed here
# rather than taken from Sentry::Options, so that the tests notice an option
# added or lost by accident.
sub unset_options () {
  return
    map { ($_ => undef) }
    qw(_metadata attach_stacktrace background_sender before_breadcrumb before_send
    before_send_feedback before_send_log before_send_metric before_send_transaction ca_certs debug default_integrations denylist disabled_integrations dist
    dsn enable_logs environment event_scrubber functions_to_trace http_proxy http_timeout https_proxy ignore_errors
    ignore_transactions in_app_exclude in_app_include include_source_context
    integrations max_attachment_size max_breadcrumbs max_request_body_size max_spans
    max_value_length normalize_depth normalize_max_breadth org_id pii_denylist project_root
    record_sql_params release sample_rate send_client_reports send_default_pii
    server_name shutdown_timeout source_context_exclude strict_trace_continuation
    trace_propagation_targets traces_sample_rate traces_sampler transport
    transport_compression_level transport_queue_size trust_incoming_sampling);
}

# Options are immutable: tests change them by replacing them
sub set_options ($client, %changes) {
  $client->_options($client->get_options->with(\%changes));
  return;
}

1;
