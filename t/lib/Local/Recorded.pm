package Local::Recorded;
use Sentry::Internal::Base;

use Sentry::Internal::Client::Cores ();
use Exporter 'import';
use List::Util qw(first);
use Sentry::Scope;

our @EXPORT_OK = qw(
  attributes_of breadcrumbs discards http_attributes recorded_spans sent_spans
  spans_of start_root_span
);

# What the integration tests compare of what the SDK recorded

# Copies of the breadcrumbs of the isolation scope, timestamps included:
# freeze the clock (Sentry::Test::Clock) to compare them whole
sub breadcrumbs() {
  return [map { +{ %$_ } } Sentry::Scope->get_isolation_scope->breadcrumbs->@*];
}

# The discards the transport of the client in effect counted, as [reason,
# category, quantity]; of byte categories only whether there were bytes,
# their number depends on the serialization
sub discards() {
  return [
    map {
      [
        $_->{reason},
        $_->{category},
        $_->{category} =~ /_byte\z/ ? $_->{quantity} > 0 : $_->{quantity},
      ]
    } Sentry::Internal::Client::Cores->current->transport->discarded_events->@*,
  ];
}

# A root span, active in the current scope, as a request's would be
sub start_root_span(%attributes) {
  return Sentry::Scope->get_current_scope->start_span({
    name => 'GET /',
    parent_span => undef,
    attributes => { 'sentry.op' => 'http.server', %attributes },
  });
}

# The spans the client in effect sent (its transport keeps them, e.g. a
# Sentry::Transport::Memory as with Sentry::Test), those it still holds
# sent first, oldest first, with plain attribute values
sub sent_spans() {
  my $client = Sentry::Scope->get_client;
  Sentry::Internal::Client::Cores->of($client)->send_buffered('span');
  return [
    map {
      my $attributes = $_->{attributes};
      +{
        $_->%*,
        attributes => {
          map { ($_ => $attributes->{$_}{value}) } keys $attributes->%*,
        },
      };
    } Sentry::Internal::Client::Cores->of($client)->transport->spans->@*,
  ];
}

# What every span gets, of the client and the scopes: not what an
# integration recorded
use constant _COMMON => {
  map { ($_ => 1) } qw(
    sentry.segment.id sentry.segment.name sentry.trace_lifecycle sentry.sdk.name
    sentry.sdk.version sentry.origin sentry.op sentry.platform sentry.release
    sentry.environment os.name user.id user.email user.ip_address user.name
    user_agent.original sentry.is_localhost
  ),
};

# The attributes of a sent span (see sent_spans) an integration recorded
sub attributes_of($span) {
  my $attributes = $span->{attributes};
  return {
    map { ($_ => $attributes->{$_}) }
      grep { !_COMMON->{$_} }
      keys $attributes->%*,
  };
}

# The attributes of the span of an outgoing HTTP request whose breadcrumb
# has $data: url.full is its url with the query (a fragment comes in
# %more), server.address and server.port those of the url, unless relative
# (its status code also a string, see Sentry::Internal::Tracing::LegacyInsightsAttributes)
use constant _DEFAULT_PORTS => { http => 80, https => 443 };

sub http_attributes($data, %more) {
  my %attributes = $data->%*;
  my $url = delete $attributes{url};
  my ($scheme, $host, $port) = $url =~ m{\A(\w+)://([^/:]+)(?::(\d+))?};
  my $status_code = $attributes{'http.response.status_code'};
  return {
    'url.full' => $url . ($attributes{'http.query'} // ''),
    defined $host
      ? (
        'server.address' => $host,
        'server.port' => 0 + ($port // _DEFAULT_PORTS->{$scheme}),
      )
      : (),
    defined $status_code ? ('sentry.status_code' => "$status_code") : (),
    %attributes,
    %more,
  };
}

# The spans of the trace of a root span (see sent_spans) but that root as
# [op, name, status, origin, parent's name], in the order they ended. The
# root is called "root".
sub spans_of($root, $spans = sent_spans()) {
  my @trace = grep { $_->{trace_id} eq $root->{trace_id} } $spans->@*;
  my %name_of = map { ($_->{span_id} => $_->{name}) } @trace;
  $name_of{$root->{span_id}} = 'root';
  return [
    map {
      [
        $_->{attributes}->@{qw(sentry.op)},
        $_->{name},
        $_->{status},
        $_->{attributes}{'sentry.origin'},
        $name_of{$_->{parent_span_id} // ''},
      ]
    }
      grep { $_->{span_id} ne $root->{span_id} }
      @trace,
  ];
}

# Runs $code in a root span and returns the spans it recorded (see
# spans_of), followed by what $code returned
sub recorded_spans($code) {
  my ($root, @result) = Sentry::Scope->with_scope(sub ($scope) {
    my $root = start_root_span();
    my @result = $code->();
    $root->end;
    return ($root, @result);
  });
  my $spans = sent_spans();
  my $sent = first { $_->{span_id} eq "@{[ $root->span_id ]}" } $spans->@*;
  return [spans_of($sent, $spans), @result];
}

1;
