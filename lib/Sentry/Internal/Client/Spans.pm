package Sentry::Internal::Client::Spans;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type qw(instance_of);
use POSIX                  qw(uname);
use Sentry::Internal::Attributes
  qw(request_attributes typed_attributes user_agent);
use Sentry::Internal::Hook              qw(call_hook);
use Sentry::Internal::JSON              qw(false true);
use Sentry::Internal::Logger            qw(logger);
use Sentry::Internal::Normalizer        ();
use Sentry::Internal::DataCategory      ();
use Sentry::Internal::SpanStatus        ();
use Sentry::Internal::TransactionSource ();
use Sentry::Internal::Tracing::LegacyInsightsAttributes
  qw(legacy_insights_attributes);
use Sentry::Internal::Try   qw(try_catch);
use Sentry::Internal::Value qw(deep_copy);

# https://develop.sentry.dev/sdk/telemetry/spans/#single-span-processing-pipeline
# What a client does with a span that ended (captureSpan): the attributes
# every span gets (of the client and the scopes), the data of the scopes
# the root span gets (contexts, request), the integrations'
# process_span, before_send_span (which cannot drop a span), the
# attributes Sentry's Insights pages need (see
# Sentry::Internal::Tracing::LegacyInsightsAttributes), and into the buffer. What is not to be sent was never recorded (see
# ignore_spans), unless its root span was ignored later.

# The client's options (read-only), its Sentry::Internal::Client::Sender and
# Sentry::Internal::Client::Scheduler; its Sentry::Internal::Client::Integrations
has options   => (required => 1, isa => instance_of('Sentry::Options'));
has sender    => (isa      => instance_of('Sentry::Internal::Client::Sender'));
has scheduler => (isa => instance_of('Sentry::Internal::Client::Scheduler'));
has integrations =>
  (required => 1, isa => instance_of('Sentry::Internal::Client::Integrations'));

# $scope: the scopes in effect merged (attributes, client, contexts,
# request, user). $client goes to process_span.
sub capture ($self, $span, $scope, $client) {
  my $options = $self->options;
  my $root    = $span->root_span;
  if (my $reason = $span->drop_reason) {
    return $self->sender->record_lost_event($reason,
      Sentry::Internal::DataCategory::SPAN, 1);
  }

  my $payload = $span->to_payload;
  my $request = _request($options, $root, $scope);

# The span's own first, then those of the scopes, then the SDK's:
# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#scope-precedence
  $scope->attributes->apply_to($payload->{attributes});
  _set_missing($payload->{attributes},
    $self->_common_attributes($root, $scope, $request));
  _set_missing($payload->{attributes},
    $self->_root_attributes($root, $scope, $request))
    if $payload->{is_segment};

  for my $integration ($self->integrations->overriding('process_span')->@*) {
    try_catch(
      sub { $integration->process_span($payload, $client) },
      sub ($error) {
        logger->error(
          ref($integration)
            . " failed to process the span, sending it as it is: $error");
      }
    );
  }

  $payload->{attributes} = _normalized($options, $payload->{attributes});
  $payload->{links}      = [
    map {
      ref $_->{attributes} eq 'HASH'
        ? { $_->%*, attributes => _normalized($options, $_->{attributes}) }
        : $_
    } $payload->{links}->@*
    ]
    if $payload->{links};
  $payload = _before_send_span($options, $payload);
  _set_missing($payload->{attributes},
    legacy_insights_attributes($payload->{attributes}));
  $self->scheduler->add(
    span => {
      payload      => _serialized($payload),
      root         => $root,
      segment_name => _root_name($root),
    }
  );
  return;
}

# The spans of a root span dropped once started that wait in the buffer;
# those sent already are beyond recall
sub drop_buffered ($self, $root) {
  my $dropped = $self->scheduler->get('span')->drop_spans_of($root);
  $self->sender->record_lost_event($root->drop_reason,
    Sentry::Internal::DataCategory::SPAN, $dropped)
    if $dropped;
  return;
}

sub _root_name ($root) {
  return length $root->get_name ? $root->get_name : '<unlabeled span>';
}

# https://develop.sentry.dev/sdk/telemetry/spans/#common-attribute-keys
# The user as with events: the application set it, whatever
# send_default_pii says
sub _common_attributes ($self, $root, $scope, $request) {
  my $options = $self->options;
  my $sdk     = $self->sender->sdk // {};
  my $user    = $scope->user       // {};
  return (
    'sentry.segment.name'    => _root_name($root),
    'sentry.segment.id'      => "@{[ $root->span_id ]}",
    'sentry.trace_lifecycle' => 'stream',
    'sentry.sdk.name'        => $sdk->{name},
    'sentry.sdk.version'     => $sdk->{version},
    'sentry.origin'          => 'manual',
    'sentry.platform'        => 'perl',
    'sentry.release'         => $options->release,
    'sentry.environment'     => $options->environment,
    'sentry.is_localhost'    => _is_localhost($scope) ? true : false,
    'os.name'                => _os($scope)->{name},
    'user.id'                => defined $user->{id} ? "$user->{id}" : undef,
    'user.email'             => $user->{email},
    'user.ip_address'        => $user->{ip_address},
    'user.name'              => $user->{username},
    'user_agent.original'    => user_agent($request),
  );
}

sub _is_localhost ($scope) {
  my $request = $scope->request;
  return $request && $request->is_localhost;
}

# What transactions carried, on the root span (as Relay maps them): the
# source of the name, the server, the contexts known to Sentry's
# conventions, the request. Not the tags: attributes of streamed spans use
# the keys of Sentry's conventions
# (https://develop.sentry.dev/sdk/telemetry/spans/#attribute-conventions).
sub _root_attributes ($self, $root, $scope, $request) {
  my $options  = $self->options;
  my $contexts = $scope->contexts      // {};
  my $runtime  = $contexts->{runtime}  // _runtime();
  my $response = $contexts->{response} // {};
  return (
    Sentry::Internal::TransactionSource::ATTRIBUTE() => $root->name_source
      // Sentry::Internal::TransactionSource::CUSTOM->value,
    'server.address'            => $options->server_name,
    'sentry.dist'               => $options->dist,
    'sentry.sdk.integrations'   => [map { ref $_ } $self->integrations->active],
    'os.version'                => _os($scope)->{version},
    'process.runtime.name'      => $runtime->{name},
    'process.runtime.version'   => $runtime->{version},
    'http.response.status_code' => $response->{status_code},
    request_attributes($request)->%*,
  );
}

# A request set on the root span by the application, else the one served:
# the reduced request data (method, URL, query and the headers that
# describe it), already scrubbed
sub _request ($options, $root, $scope) {
  return $root->request if ref $root->request eq 'HASH';
  my $request = $scope->request;
  my $data    = $request && $request->data or return undef;
  return try_catch(
    sub { $data->reduced($options) },
    sub ($error) {
      logger->error("Reading the request for a span failed: $error");
      return undef;
    }
  );
}

sub _os ($scope) {
  my $os = ($scope->contexts // {})->{os};
  return $os if ref $os eq 'HASH';
  state $system = do {
    local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
    my ($name, undef, $version) = eval { uname() };
    +{ name => $name // $^O, version => $version };
  };
  return $system;
}

sub _runtime () {
  return { name => 'perl', version => sprintf('%vd', $^V) };
}

# Empty attributes are left out, set ones are not replaced
sub _set_missing ($attributes, %add) {
  for my $key (keys %add) {
    my $value = $add{$key};
    next if exists $attributes->{$key} || !defined $value;
    next if ref $value eq 'ARRAY' && !$value->@*;
    next if !ref $value           && $value eq '';
    $attributes->{$key} = $value;
  }
  return;
}

# No cycles, objects as their string or TO_JSON data, strings cut (see
# Normalizer::MAX_ATTRIBUTE_LENGTH). Not scrubbed: what
# integrations collect was scrubbed when they collected it, what the
# application sets is sent as it set it (see
# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing).
sub _normalized ($options, $attributes) {
  return Sentry::Internal::Normalizer->for_attributes($options)
    ->normalize_attributes($attributes);
}

# The hook gets a deep copy with plain attributes and may change name and
# attributes; it cannot drop the span. Spec: telemetry/spans/#data-scrubbing
sub _before_send_span ($options, $payload) {
  my $hook     = $options->before_send_span or return $payload;
  my $copy     = deep_copy($payload);
  my $returned = call_hook(before_send_span => $hook, $copy, {}, 'its changes');
  return $payload if !$returned->is_ok;
  my $result = $returned->value;
  if (ref $result ne 'HASH') {
    logger->warn(
      'before_send_span returned no hash, sending the span unchanged');
    return $payload;
  }
  my %changed = $payload->%*;
  $changed{name} = "$result->{name}"
    if defined $result->{name} && !ref $result->{name};
  $changed{attributes} = { $result->{attributes}->%* }
    if ref $result->{attributes} eq 'HASH';
  my $status = Sentry::Internal::SpanStatus->parse($result->{status});
  $changed{status} = $status->value if $status;
  return \%changed;
}

sub _serialized ($payload) {
  return {
    $payload->%*,
    attributes => typed_attributes($payload->{attributes}),
    $payload->{links}
    ? (
      links => [
        map {
          ref $_->{attributes} eq 'HASH'
            ? { $_->%*, attributes => typed_attributes($_->{attributes}) }
            : $_
        } $payload->{links}->@*
      ]
      )
    : (),
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Spans - Internal: the spans of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs
C<capture_span> of C<Sentry::Internal::Client::Core>: the
L<processing of a span|https://develop.sentry.dev/sdk/telemetry/spans/#single-span-processing-pipeline>
that ended, from the attributes every span gets to the buffer (see
L<Sentry::Internal::Client::Buffer::Spans>).

=cut
