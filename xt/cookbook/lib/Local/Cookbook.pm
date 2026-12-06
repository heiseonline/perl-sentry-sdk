package Local::Cookbook;
use Sentry::Internal::Base;

use Exporter 'import';
use Local::Event qw(message_event);
use Local::Match qw(anything hex_id integer number of_type string_matching
  timestamp uuid);

our @EXPORT_OK
  = qw(child_span error_event log_record log_template metric mojo_app
  request_error_event
  request_root_span);

# The whole event of a captured exception, as Local::Event's message_event,
# with the modules the test happens to have loaded. $exception: the
# exception value without its stack trace and the fingerprint of its
# context lines (group_by_context_line), which depend on the caller.
sub error_event ($exception, %fields) {
  return message_event(
    level       => 'error',
    modules     => of_type('HASH'),
    fingerprint => of_type('ARRAY'),
    exception   => {
      values => [{
        mechanism  => { handled => !!1, type => 'generic' },
        stacktrace => of_type('HASH'),
        $exception->%*,
      }]
    },
    %fields,
  );
}

# A Mojolicious application with the plugin, initialized by the recipe or
# the test, and quiet: the errors of the recipes are expected
sub mojo_app () {
  require Mojolicious;
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->plugin('SentrySDK');
  return $app;
}

# The whole event of an exception an action of mojo_app died with, the
# request's headers and environment matched by kind. $path: the route's;
# request in %fields: more of the request's data.
sub request_error_event ($method, $path, $value, %fields) {
  my $request = delete $fields{request} // {};
  return error_event(
    {
      mechanism => { handled => !!0, type => 'auto.http.mojolicious' },
      type      => 'Error',
      value     => $value,
    },
    contexts => {
      os      => of_type('HASH'),
      runtime => of_type('HASH'),
      trace   => {
        parent_span_id => hex_id(16),
        span_id        => hex_id(16),
        trace_id       => uuid(),
      },
    },
    request => {
      env     => of_type('HASH'),
      headers => of_type('HASH'),
      method  => $method,
      url     => string_matching(qr{\A http://[^/]+ \Q$path\E \z}x),
      $request->%*,
    },
    transaction => "$method $path",
    %fields,
  );
}

# The whole root span of a request to mojo_app, its attributes (which
# depend on the machine and the framework's version) matched by kind. A
# field given as undef must not exist, e.g. the parent of a request
# without an incoming trace.
sub request_root_span ($name, %fields) {
  my %span = (
    attributes      => of_type('HASH'),
    end_timestamp   => number(),
    is_segment      => !!1,
    name            => $name,
    parent_span_id  => hex_id(16),
    span_id         => hex_id(16),
    start_timestamp => number(),
    status          => 'ok',
    trace_id        => uuid(),
    %fields,
  );
  delete @span{ grep { !defined $span{$_} } keys %span };
  return \%span;
}

# The whole span a recipe starts under a root span: its own attributes as
# given, those every child span gets matched by kind
sub child_span ($name, $attributes, %fields) {
  my %common = map { ($_ => { type => 'string', value => anything() }) }
    qw(os.name sentry.environment sentry.origin sentry.platform
    sentry.sdk.name sentry.sdk.version sentry.segment.id sentry.segment.name
    sentry.trace_lifecycle);
  return request_root_span(
    $name,
    attributes => {
      %common,
      'sentry.is_localhost' => { type => 'boolean', value => anything() },
      $attributes->%*,
    },
    is_segment => !!0,
    %fields,
  );
}

# The attributes every log and metric gets, matched by kind
sub _telemetry_attributes () {
  return (
    'sentry.environment'  => { type => 'string',  value => 'production' },
    'sentry.sdk.name'     => { type => 'string',  value => 'sentry.perl' },
    'sentry.sdk.version'  => { type => 'string',  value => anything() },
    'server.address'      => { type => 'string',  value => anything() },
    'sentry.is_localhost' => { type => 'boolean', value => anything() },
  );
}

# The whole log of the given level and body. $attributes: its own, e.g.
# the message template and its parameters (see log_template)
sub log_record ($level, $body, $attributes, %fields) {
  my %numbers = (info => 9, warn => 13, error => 17);
  return {
    attributes      => { _telemetry_attributes(), $attributes->%* },
    body            => $body,
    level           => $level,
    severity_number => $numbers{$level},
    timestamp       => timestamp(),
    trace_id        => uuid(),
    %fields,
  };
}

# The attributes of a log's message template and its parameters
sub log_template ($template, @parameters) {
  my $index = 0;
  return {
    'sentry.message.template' => { type => 'string', value => $template },
    map { ('sentry.message.parameter.' . $index++ => $_) } @parameters,
  };
}

# The whole metric of the type, name and value, with its own attributes
sub metric ($type, $name, $value, $attributes = {}, %fields) {
  return {
    attributes => {
      _telemetry_attributes(),
      'sentry.timestamp.sequence' =>
        { type => 'integer', value => integer() },
      $attributes->%*,
    },
    name      => $name,
    timestamp => timestamp(),
    trace_id  => uuid(),
    type      => $type,
    value     => $value,
    %fields,
  };
}

1;
