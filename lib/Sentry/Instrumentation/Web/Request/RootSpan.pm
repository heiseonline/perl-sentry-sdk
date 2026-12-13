package Sentry::Instrumentation::Web::Request::RootSpan;
use Sentry::Internal::Base -base;

use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::StatusCodes              ();
use Sentry::Internal::Tracing::SpanStart       ();
use Sentry::Internal::TransactionSource        ();
use Sentry::Internal::Transport::ClientReports qw(EVENT_PROCESSOR);
use Sentry::Scope                              ();
use Sentry::Tracing::NoopSpan                  ();

# The http.server root span of a request served, from its start to its
# end: one that records nothing without client, for OPTIONS requests and
# when not sampled, whose name and trace the request's events still get.
# None once dropped.

has span => (is => 'ro');

# A recorded one, unless there is no client. $start: isolation and current
# (the request's scopes), name, source (a
# Sentry::Internal::TransactionSource), route, origin. Also without
# incoming trace: errors outside the span belong to its trace.
sub start ($class, $context, $capture, $start) {
  my $span
    = $context->client->is_active
    ? _traced($context, $capture, $start)
    : _untraced($context, $start);

  # Blessed, not checked by new: every request starts one
  return bless { span => $span }, $class;
}

sub _untraced ($context, $start) {
  my ($isolation, $current) = $start->@{qw(isolation current)};
  return Sentry::Tracing::NoopSpan->start_untraced(
    $context->core,
    name                => $start->{name},
    propagation_context => $isolation->propagation_context,
    scopes              => [$isolation, $current],
  );
}

# With the request as known at its start, which ignore_spans and
# traces_sampler see. OPTIONS requests (CORS preflights) get none unless
# asked for:
# https://develop.sentry.dev/sdk/telemetry/traces/#traceoptionsrequests
sub _traced ($context, $capture, $start) {
  my $options = $context->options;
  return _untraced($context, $start)
    if !$options->trace_options_requests && $capture->method eq 'OPTIONS';

  return Sentry::Internal::Tracing::SpanStart::start(
    $start->{current},
    {
      name        => $start->{name},
      parent_span => undef,
      attributes  => {
        $capture->span_attributes($options)->%*,
        'sentry.op'                                      => 'http.server',
        'sentry.origin'                                  => $start->{origin},
        Sentry::Internal::TransactionSource::ATTRIBUTE() =>
          $start->{source}->value,
        defined $start->{route} ? ('http.route' => $start->{route}) : (),
      },
      propagation_context => $start->{isolation}->propagation_context,
      sampling_context    => $capture->sampling_context($options),
    },
    $context->client
  );
}

# The request began without client, which init gave it now: the span
# stays one that records nothing, in the trace the request continued
sub join_trace ($self, $propagation_context) {
  my $span = $self->span or return $self;
  $span->join_trace($propagation_context);
  return $self;
}

sub set_name ($self, $name, $source) {
  my $span = $self->span or return undef;
  $span->set_name($name, $source->value);
  return $span;
}

sub set_attribute ($self, $key, $value) {
  my $span = $self->span or return $self;
  $span->set_attribute($key => $value);
  return $self;
}

# Known only once a framework adopts the request: the span describes it
# as the framework does
sub describe_anew ($self, $before, $after, $options) {
  my $span = $self->span;
  return $self if !$span || !$span->is_recording;
  $span->remove_attribute($_) for keys $before->span_attributes($options)->%*;
  $span->set_attributes($after->span_attributes($options));
  return $self;
}

# ignore_spans and health checks are decided when a span starts, but a
# server integration starts the request's before the framework knows its
# route: matched once it does, the span is dropped with its children
# (counted as ignored). Options are read only for a recorded span.
sub ignore_if_matched ($self, $context) {
  my $span = $self->span;
  return $self if !$span || !$span->is_recording;
  $span->ignore
    if Sentry::Internal::Tracing::SpanStart::ignores_root_span(
      $context->options, $span->get_name, $span->get_attributes);
  return $self;
}

# For requests that turn out not to need one, e.g. static files: the span
# is neither ended nor sent
sub drop ($self) {
  my $span    = delete $self->{span} or return $self;
  my $current = Sentry::Scope->get_current_scope;
  $current->set_span(undef) if ($current->span // 0) == $span;
  return $self;
}

# With the HTTP status of the response, if known; error if the request
# failed, whatever its status. Ending it sends its trace.
sub finish ($self, $options, $http_status, $failed) {
  my $span = $self->span or return $self;
  return $self if $span->has_ended;

  # A request the client went away from keeps the status of its response
  $span->set_http_status($http_status) if $http_status;
  $span->set_status('error')           if $failed;
  _drop_of_ignored_status($options, $span);
  $span->end;
  return $self;
}

# https://develop.sentry.dev/sdk/telemetry/traces/#traceignorestatuscodes:
# by the status of the span, whoever set it
sub _drop_of_ignored_status ($options, $span) {
  my $status = $span->get_attribute('http.response.status_code') // return;
  return
    if !Sentry::Internal::StatusCodes->of($options->trace_ignore_status_codes)
    ->contains($status);

  logger->log(
    "Not sending '@{[ $span->get_name ]}': its HTTP status $status is in "
      . 'trace_ignore_status_codes',
    'Tracing'
  );
  $span->drop(EVENT_PROCESSOR);
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::Request::RootSpan - Internal: the root span of a request

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
C<http.server> root span of L<Sentry::Instrumentation::Web::Request> from
its start to its end: started with what the request's
L<Sentry::Instrumentation::Web::Request::Capture> reads, renamed, matched
against C<ignore_spans> once the route is known, dropped, and ended with
the HTTP status unless C<trace_ignore_status_codes> has it.

=head1 METHODS

=head2 start

  my $root = Sentry::Instrumentation::Web::Request::RootSpan->start(
    $call_context, $capture,
    { isolation => $isolation, current => $current, name => $name,
      source => $source, route => $route, origin => $origin });

=head2 span

The span, undef once dropped.

=head2 set_name, set_attribute, describe_anew, ignore_if_matched, join_trace, drop, finish

=cut
