package Sentry::Internal::Client::Spans;
use Sentry::Internal::Base -base;

use POSIX                        qw(uname);
use Sentry::Internal::Attributes qw(request_attributes typed_attributes);
use Sentry::Internal::Hook       qw(call_hook);
use Sentry::Internal::JSON       qw(false true);
use Sentry::Internal::Logger     qw(logger);
use Sentry::Internal::Normalizer ();
use Sentry::Internal::Tracing::LegacyInsightsAttributes
  qw(legacy_insights_attributes);
use Sentry::Internal::Try qw(try_catch);

# https://develop.sentry.dev/sdk/telemetry/spans/#single-span-processing-pipeline
# What a client does with a span that ended (captureSpan): the attributes
# every span gets (of the client and the scopes), the data of the scopes
# the root span gets (contexts, request, tags), the integrations'
# process_span, before_send_span (which cannot drop a span), the
# attributes Sentry's Insights pages need (see
# Sentry::Internal::Tracing::LegacyInsightsAttributes), and into the buffer. What is not to be sent was never recorded (see
# ignore_spans), unless its root span was ignored later.

# The client's options (read-only), its Sentry::Internal::Client::Sender and
# Sentry::Internal::Client::Buffers; its Sentry::Internal::Client::Integrations
has options => sub { die 'options is required' };
has [qw(sender buffers)];
has integrations => sub { die 'integrations is required' };

# $scope: the scopes in effect merged (attributes, client, contexts,
# request, tags, user). $client goes to process_span.
sub capture ($self, $span, $scope, $client) {
  my $options = $self->options;
  my $root    = $span->root_span;
  if (my $reason = $root->drop_reason) {
    return $self->sender->record_lost_event($reason, span => 1);
  }

  my $payload = $span->to_payload;
  my $request = _request($root, $scope);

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
  $self->buffers->add(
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
  my $dropped = $self->buffers->get('span')->drop_spans_of($root);
  $self->sender->record_lost_event($root->drop_reason, span => $dropped)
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
    'sentry.release'         => $options->{release},
    'sentry.environment'     => $options->{environment},
    'sentry.is_localhost'    => _is_localhost($scope) ? true : false,
    'os.name'                => _os($scope)->{name},
    'user.id'                => defined $user->{id} ? "$user->{id}" : undef,
    'user.email'             => $user->{email},
    'user.ip_address'        => $user->{ip_address},
    'user.name'              => $user->{username},
    'user_agent.original'    => _header($request, 'User-Agent'),
  );
}

sub _is_localhost ($scope) {
  my $request = $scope->request;
  return $request && $request->is_localhost;
}

# What transactions carried, on the root span (as Relay maps them): the
# source of the name, the server, the contexts known to Sentry's
# conventions, the request, the tags
sub _root_attributes ($self, $root, $scope, $request) {
  my $options  = $self->options;
  my $contexts = $scope->contexts      // {};
  my $runtime  = $contexts->{runtime}  // _runtime();
  my $response = $contexts->{response} // {};
  my $tags     = $scope->tags          // {};
  return (
    'sentry.segment.name.source' => $root->name_source // 'custom',
    'server.address'             => $options->{server_name},
    'sentry.dist'                => $options->{dist},
    'sentry.sdk.integrations'   => [map { ref $_ } $self->integrations->active],
    'os.version'                => _os($scope)->{version},
    'process.runtime.name'      => $runtime->{name},
    'process.runtime.version'   => $runtime->{version},
    'http.response.status_code' => $response->{status_code},
    request_attributes($request)->%*,
    (map { ($_ => $tags->{$_}) } keys $tags->%*),
  );
}

# A request set on the root span by the application, else the one served:
# the reduced request data (method, URL, query and the headers that
# describe it), already scrubbed
sub _request ($root, $scope) {
  return $root->request if ref $root->request eq 'HASH';
  my $request = $scope->request;
  my $data    = $request && $request->data or return undef;
  return try_catch(
    sub { $data->reduced },
    sub ($error) {
      logger->error("Reading the request for a span failed: $error");
      return undef;
    }
  );
}

sub _header ($request, $name) {
  return undef if ref $request ne 'HASH' || ref $request->{headers} ne 'HASH';
  my $value = $request->{headers}{$name};
  return ref $value eq 'ARRAY' ? $value->[0] : $value;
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

# No cycles, objects as their string or TO_JSON data. Not scrubbed: what
# integrations collect was scrubbed when they collected it, what the
# application sets is sent as it set it (see
# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing).
sub _normalized ($options, $attributes) {
  my $normalizer = Sentry::Internal::Normalizer->for_event($options);
  my %normalized = $attributes->%*;
  $_ = $normalizer->normalize($_) for grep {ref} values %normalized;
  return \%normalized;
}

# The hook gets a deep copy with plain attributes and may change name and
# attributes; it cannot drop the span. Spec: telemetry/spans/#data-scrubbing
sub _before_send_span ($options, $payload) {
  my $hook = $options->{before_send_span} or return $payload;
  my $copy = _deep_copy($payload);
  my ($result, $failed)
    = call_hook(before_send_span => $hook, $copy, {}, 'its changes');
  return $payload if $failed;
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
  $changed{status} = $result->{status}
    if defined $result->{status}
    && ($result->{status} eq 'ok' || $result->{status} eq 'error');
  return \%changed;
}

# Of normalized data (attributes of span and links): hashes, lists and
# plain values, no cycles
sub _deep_copy ($data) {
  return
    ref $data eq 'HASH'
    ? { map { ($_ => _deep_copy($data->{$_})) } keys $data->%* }
    : ref $data eq 'ARRAY' ? [map { _deep_copy($_) } $data->@*]
    :                        $data;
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
L<Sentry::Client/"capture_span">: the
L<processing of a span|https://develop.sentry.dev/sdk/telemetry/spans/#single-span-processing-pipeline>
that ended, from the attributes every span gets to the buffer (see
L<Sentry::Internal::Client::Buffer::Spans>).

=cut
