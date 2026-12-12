package Sentry::Instrumentation::Web::Request;
use Sentry::Internal::Base -base;

use Exporter                                           qw(import);
use Sentry::Internal::StatusCodes                      ();
use Scalar::Util                                       qw(weaken);
use Sentry::Instrumentation                            qw(guarded);
use Sentry::Internal::CallContext                      ();
use Sentry::Internal::CallContext::Epoch               ();
use Sentry::Internal::Init                             ();
use Sentry::Internal::Logger                           qw(logger);
use Sentry::Internal::Runtime                          ();
use Sentry::Internal::Attributes                       qw(header_attributes);
use Sentry::Scope                                      ();
use Sentry::Internal::ReleaseHealth::Session           qw(REQUEST);
use Sentry::Internal::Tracing::SpanStart               ();
use Sentry::Tracing::NoopSpan                          ();
use Sentry::Internal::Transport::ClientReports         qw(EVENT_PROCESSOR);
use Sentry::Internal::Transport::Queue                 ();
use Sentry::Internal::Try                              qw(try_catch);
use Sentry::Internal::URL                              ();
use Sentry::Internal::Parameterize                     qw(parameterize_segment);
use Sentry::Internal::TransactionSource                ();
use Sentry::Internal::Text                             qw(trim);
use Sentry::Internal::Value                            qw(without_empty);
use Sentry::Instrumentation::Web::Request::Handle      ();
use Sentry::Instrumentation::Web::RequestData::Adopted ();

# Its wrappers sit between the application and the code it calls: croak
# reports the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(http_method http_transaction_name);

has data     => (is => 'rw');    # Sentry::Instrumentation::Web::RequestData
has span     => (is => 'rw');    # the root span of the request
has session  => (is => 'rw');    # of release health
has failed   => (is => 'rw', default => 0);
has finished => (is => 'rw', default => 0);

# Whether the server sends what is due while it waits for requests (see
# send_due of the client core), as Mojolicious' loop does
has sends_due_while_waiting => (default => !!0);

# Of servers that read the HTTP status from the CGI header the application
# prints (CGI, FastCGI): the status a nested adapter falls back to
has 'response_header';           # Sentry::Instrumentation::Web::CGIHeader

# The isolation scope of the request, which holds the request: weakly
has _isolation => (is => 'rw');

# What its phases work with (see Sentry::Internal::CallContext): resolved as
# it begins, again in a later phase if the application called init or
# set_client in between (e.g. CGI::Application's plugin in the first
# request); the epoch it was resolved in tells with one comparison
has _context => (is => 'ro');
has _epoch   => (is => 'ro', default => -1);

sub _call_context ($self) {
  my $epoch = Sentry::Internal::CallContext::Epoch::current();
  return $self->{_context} if $self->{_epoch} == $epoch;
  $self->{_epoch} = $epoch;
  return $self->{_context} = Sentry::Internal::CallContext->current;
}

# Began without client: its trace and id are read once init gives it one
has _awaits_client => (is => 'rw', default => !!0);

# The request being served in the scopes in effect, if any
sub current ($class) {
  my $request = Sentry::Scope->get_isolation_scope->request;
  return $request && !$request->finished ? $request : undef;
}

# Runs $cb in scopes of its own unless a request is being served already:
# then the outer adapter (a server integration, a middleware) made them
sub in_scopes ($class, $cb) {
  return $class->current
    ? $cb->(Sentry::Scope->get_isolation_scope)
    : Sentry::Scope->with_isolation_scope($cb);
}

# Starts a request in the isolation scope in effect, which belongs to it, or
# adopts the one already started there. %args: data, name, source, route
# (names the request instead of name and source, see set_route), origin
# (of the span), response_header, hold (hold sending until release,
# default 1) and sends_due_while_waiting. Returns the adapter's
# Sentry::Instrumentation::Web::Request::Handle.
sub begin ($class, %args) {
  if (my $outer = $class->current) {
    if    (defined $args{route}) { $outer->set_route($args{route}) }
    elsif (defined $args{name}) { $outer->set_name($args{name}, $args{source}) }

    # The framework handles the request: its origin, not the server's
    $outer->span->set_attribute('sentry.origin' => $args{origin})
      if defined $args{origin} && $outer->span;

    $outer->_adopt_data($args{data}) if $args{data};
    return Sentry::Instrumentation::Web::Request::Handle->new(
      request => $outer);
  }

  my $self = $class->new(
    data                    => $args{data},
    response_header         => $args{response_header},
    sends_due_while_waiting => !!$args{sends_due_while_waiting},
  );
  my $context = $self->_call_context;
  Sentry::Internal::Runtime->runs_web_application;

  # Without a client nothing of the request is sent, and most such
  # processes never get one: what needs the request read (its trace and
  # id) waits until init gives it one during the request, see
  # _adopt_client. Until then it shares the trace of the process,
  # which costs no ids per request.
  my $has_client = $context->client->is_active;

  # Persistent processes serve many requests, each is a trace of its own
  # or continues the caller's. What the process did before belongs to no
  # request.
  my $isolation = Sentry::Scope->get_isolation_scope;
  my $current   = Sentry::Scope->get_current_scope;
  $_->set_span(undef)->set_transaction_name(undef) for $isolation, $current;
  $isolation->clear_breadcrumbs->last_event_id(undef);
  $isolation->request($self)->start_unit_of_work;
  weaken($self->_isolation($isolation)->{_isolation});
  $self->session(_start_session($context, $isolation));

  if   ($has_client) { $self->_read_trace_and_id }
  else               { $self->_awaits_client(!!1) }

  # Events of a request whose span is not recorded get its name, too
  my $route = $args{route};
  my $source
    = defined $route
    ? Sentry::Internal::TransactionSource::ROUTE
    : Sentry::Internal::TransactionSource->of($args{source});
  my $name = _parameterize(
    defined $route
    ? http_transaction_name($self->_method, $route)
    : $args{name} // '<unlabeled request>',
    $source
  );
  $isolation->transaction_name($name)->transaction_source($source->value);

  # Also without incoming trace: errors outside the span belong to its trace
  $self->span(
    $has_client
    ? $self->_start_span(
      $context, $current,
      $isolation,
      {
        name   => $name,
        source => $source->value,
        route  => $route,
        origin => $args{origin} // 'auto.http',
      }
      )
    : _start_untraced($context, $current, $isolation, $name)
  );

  # The hold stays with the adapter: the scope and the span refer to each
  # other until the span ends, and an abandoned request must not hold
  # sending back for the rest of the process
  return Sentry::Instrumentation::Web::Request::Handle->new(
    request => $self,
    owner   => 1,
    ($args{hold} // 1)
    ? (_hold => Sentry::Internal::Transport::Queue->hold)
    : (),
  );
}

# Sentry::SDK->init made a client: the request in effect began without,
# and gets what needed one, as if it had had it from its start. Its span
# stays one that records nothing: the client came after the request began.
Sentry::Internal::Init->on_client(sub ($) { _adopt_client() });

sub _adopt_client () {
  my $self = __PACKAGE__->current or return;
  return if !$self->_awaits_client;
  $self->_awaits_client(!!0);
  my $isolation = $self->_isolation or return;
  guarded(sub {
    $self->_read_trace_and_id;
    my $span = $self->span;
    $span->join_trace($isolation->propagation_context) if $span;
  });
  return;
}

# The incoming trace, and the id of the request its events are tagged with
sub _read_trace_and_id ($self) {
  my $isolation = $self->_isolation;
  $isolation->continue_trace(_headers($self->data));
  guarded(sub {
    my $request_id = $self->data && $self->data->request_id;
    $isolation->set_tag(request_id => $request_id) if defined $request_id;
  });
  return;
}

sub _start_untraced ($context, $current, $isolation, $name) {
  return Sentry::Tracing::NoopSpan->start_untraced(
    $context->core,
    name                => $name,
    propagation_context => $isolation->propagation_context,
    scopes              => [$isolation, $current],
  );
}

# https://develop.sentry.dev/sdk/telemetry/spans/#attributes-at-span-start: with the
# request as known at its start, which ignore_spans and traces_sampler
# see. OPTIONS requests (CORS preflights) get none unless asked for:
# https://develop.sentry.dev/sdk/telemetry/traces/#traceoptionsrequests
sub _start_span ($self, $context, $current, $isolation, $start) {
  my $options = $context->options;
  return _start_untraced($context, $current, $isolation, $start->{name})
    if !$options->trace_options_requests && $self->_method eq 'OPTIONS';

  return Sentry::Internal::Tracing::SpanStart::start(
    $current,
    {
      name        => $start->{name},
      parent_span => undef,
      attributes  => {
        $self->_start_attributes($options)->%*,
        'sentry.op'                                      => 'http.server',
        'sentry.origin'                                  => $start->{origin},
        Sentry::Internal::TransactionSource::ATTRIBUTE() => $start->{source},
        defined $start->{route} ? ('http.route' => $start->{route}) : (),
      },
      propagation_context => $isolation->propagation_context,
      sampling_context    => _sampling_context($options, $self->data),
    },
    $context->client
  );
}

sub _method ($self) {
  my $data = $self->data or return '';
  return uc(try_catch(sub { $data->method }, sub ($) {undef}) // '');
}

# Read only for root spans that may be recorded: reading and scrubbing the
# request costs
sub _start_attributes ($self, $options) {
  my $data = $self->data;
  return {} if !$data || !$options->is_tracing_enabled;
  return try_catch(
    sub { $data->span_attributes($options) },
    sub ($error) {
      logger->error(
        "Sentry::SDK failed to read the request for its span: $error");
      return {};
    }
  );
}

# A session per request (Spec: telemetry/sessions/#session-modes). Without
# one, the errors of the request would count for the session of the process.
sub _start_session ($context, $isolation) {
  my $core = $context->core;
  $isolation->session(undef);
  return undef if !$context->options->auto_session_tracking;
  return try_catch(
    sub { $core->start_session($isolation, REQUEST) },
    sub ($error) {
      logger->error("Sentry::SDK failed to start a session: $error");
      return undef;
    }
  );
}

# For traces_sampler, which may sample by any header: the request as span
# attributes over the scrubbed ones the span starts with. Unscrubbed: it
# stays in the process. Only made for a sampler, as reading the request
# costs. Spec: telemetry/traces/#sampling-context
sub _sampling_context ($options, $data) {
  return undef if !$data || !$options->traces_sampler;
  return try_catch(
    sub {
      my $url     = $data->url;
      my $headers = _headers($data);
      return without_empty({
        'url.full'            => defined $url ? "$url" : undef,
        'url.query'           => $data->query_string,
        'http.request.method' => $data->method,
        header_attributes($headers),
      });
    },
    sub ($error) {
      logger->error(
        "Sentry::SDK failed to read the request for traces_sampler: $error");
      return undef;
    }
  );
}

sub _headers ($data) {
  return {} if !$data;
  return try_catch(
    sub { $data->normalized_headers },
    sub ($error) {
      logger->error("Sentry::SDK failed to read the request headers: $error");
      return {};
    }
  );
}

# Frameworks parse the body, which servers leave to them, and may know more
# of the request (e.g. proxy headers they trust). Where the server's view
# outlives the framework's, the server describes the request.
sub _adopt_data ($self, $framework) {
  my $server = $self->data;
  if ($server && $server->outlives_frameworks) {

    # The span keeps describing the request as the server saw it
    return $self->data(Sentry::Instrumentation::Web::RequestData::Adopted->new(
      server    => $server,
      framework => $framework
    ));
  }
  my $span   = $self->span;
  my $before = $span && $span->is_recording && $self->_span_attributes;
  $self->data($framework);
  return $self if !$before;

  # Known only now: the span describes the request as the framework does
  $span->remove_attribute($_) for keys $before->%*;
  $span->set_attributes($self->_span_attributes);
  return $self;
}

sub _span_attributes ($self) {
  return $self->_start_attributes($self->_call_context->options);
}

# sentry.is_localhost of logs, metrics and spans, the request judged as by
# Relay's localhost filter
# (https://develop.sentry.dev/sdk/telemetry/logs/#default-attributes): the
# client's address, the URL's host, the host asked for. A proxy's headers
# come first: one on the same host connects from and to 127.0.0.1, so a
# client it passes on is no local one, whatever the URL says. Once per
# request.
use constant _LOCAL_IPS   => { map { ($_ => 1) } qw(127.0.0.1 ::1) };
use constant _LOCAL_HOSTS => { map { ($_ => 1) } qw(127.0.0.1 localhost) };

sub is_localhost ($self) {
  return $self->{_is_localhost} //= try_catch(
    sub { _is_local($self->data) },
    sub ($error) {
      logger->error("Sentry::SDK failed to read the request: $error");
      return !!0;
    }
  );
}

sub _is_local ($data) {
  return !!0 if !$data;
  my $headers = $data->normalized_headers;
  my $first   = sub ($name) {
    my $value = $headers->{$name};
    return ref $value eq 'ARRAY' ? $value->[0] : $value;
  };

  my ($forwarded) = split /,/, $first->('X-Forwarded-For') // '';
  my $proxied     = length trim($forwarded // '');
  my $client      = $proxied ? $forwarded : $first->('X-Real-Ip')
    // ($data->env // {})->{REMOTE_ADDR};
  return !!1 if defined $client && _LOCAL_IPS->{ trim($client) =~ tr/[]//dr };
  return !!0 if $proxied;

  my $asked = $first->('X-Forwarded-Host');
  return _is_local_host_header($asked) if defined $asked;

  my $url = $data->url;
  my $host
    = defined $url ? lc(Sentry::Internal::URL->parse("$url")->host // '') : '';
  return !!1
    if _LOCAL_HOSTS->{$host} || $host =~ /\.(?:localhost|127\.0\.0\.1)\z/;
  my $header = $first->('Host');
  return defined $header && _is_local_host_header($header);
}

# Compared without port, as Relay compares the Host header
sub _is_local_host_header ($value) {
  my ($name) = $value =~ /\A\[/ ? $value =~ /\A\[([^\]]*)/ : split /:/, $value;
  return !!(defined $name && _LOCAL_HOSTS->{ lc $name });
}

# Methods of RFC 9110 and PATCH. Clients may send any token, and each
# would make transaction names of its own: others are "_OTHER", like in
# OpenTelemetry's semantic conventions (which don't upper-case). None is
# GET, as in CGI.
use constant _KNOWN_METHODS => { map { ($_ => 1) }
    qw(GET HEAD POST PUT DELETE CONNECT OPTIONS TRACE PATCH) };

# The name of a request: method and route, run mode or path. Public as
# Sentry::SDK->http_transaction_name.
sub http_transaction_name ($method, $target) {
  return http_method($method) . " $target";
}

sub http_method ($method) {
  return 'GET' if !length($method // '');
  my $known = uc $method;
  return _KNOWN_METHODS->{$known} ? $known : '_OTHER';
}

# Names the request once the integration knows what it is about (e.g. its
# route). $source: how the name was made, see
# https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/transaction/#transaction-annotations
# Integrations nest (server, router, framework) and each knows the request
# better than the URL: a less telling name does not replace a more telling
# one, and the one the application gave (custom) is the one it groups by.
# The name is the one of the isolation scope (see set_transaction_name in
# Sentry::Scope), whose events get it, and of the request's span.
sub set_name ($self, $name, $source) {
  $source = Sentry::Internal::TransactionSource->of($source);
  my $span = $self->_rename($name, $source);
  $self->_ignore_route($span)
    if $span && $source == Sentry::Internal::TransactionSource::ROUTE;
  return $self;
}

# The span if renamed. $source: a Sentry::Internal::TransactionSource
sub _rename ($self, $name, $source) {
  my $isolation = $self->_isolation // Sentry::Scope->get_isolation_scope;
  my $current   = Sentry::Internal::TransactionSource->parse(
    $isolation->transaction_source);
  return undef if $current && $current->outranks($source);
  $isolation->transaction_name(_parameterize($name, $source))
    ->transaction_source($source->value);
  my $span = $self->span or return undef;
  $span->set_name($isolation->transaction_name, $source->value);
  return $span;
}

# ignore_spans and health checks are decided when a span starts, but a
# server integration starts the request's before the framework knows its
# route: matched once it does, the span is dropped with its children
# (counted as ignored)
sub _ignore_route ($self, $span) {
  return if !$span->is_recording;
  $span->ignore
    if Sentry::Internal::Tracing::SpanStart::ignores_root_span(
      $self->_call_context->options,
      $span->get_name, $span->get_attributes);
  return;
}

# The route the framework matched, as its path template (e.g. /users/:id):
# the span's http.route, and the name of the request after method and route
# unless it has a more telling one. ignore_spans sees the route also when
# the application's name stays.
sub set_route ($self, $route) {
  $self->_rename(
    http_transaction_name($self->_method, $route),
    Sentry::Internal::TransactionSource::ROUTE
  );
  my $span = $self->span or return $self;
  $span->set_attribute('http.route' => $route);
  $self->_ignore_route($span);
  return $self;
}

# The function that handled the request (e.g. My::App::show), as the
# framework called it: http.server spans carry it as code.function.name
sub set_function_name ($self, $name) {
  my $span = $self->span or return $self;
  $span->set_attribute('code.function.name' => $name);
  return $self;
}

# For requests that turn out not to need one, e.g. static files: the span
# is neither ended nor sent
sub drop_span ($self) {
  my $span = $self->span or return $self;
  $self->span(undef);

  my $current = Sentry::Scope->get_current_scope;
  $current->set_span(undef) if ($current->span // 0) == $span;
  return $self;
}

# A failed request ends with status error, whatever its HTTP status
sub fail ($self) { return $self->failed(1) }

# Ends the request with the HTTP status of the response, if known. Only
# the adapter that began the request calls it, through its handle.
sub finish ($self, $http_status = undef) {
  return $self if $self->finished;
  $self->finished(1);
  my $context = $self->_call_context;
  $self->_end_session($context);

  # With the request's events, after the response, instead of whenever the
  # next log comes: a worker may wait long for its next request. A server
  # sending what is due while it waits lets logs and metrics fill their
  # batches (Spec: telemetry/logs/#buffering).
  guarded(sub { $context->core->send_buffered })
    if !$self->sends_due_while_waiting;
  return $self->finish_span($http_status);
}

# An adapter inside another one ends the span once its application has
# answered: the integrations processing spans still have the application's
# objects (e.g. closures over a weakened CGI::Application), which are gone
# when the outer adapter ends the request. What the outer one learns later
# (e.g. mod_perl's aborted connection) no longer reaches the span. The CGI
# header the server has seen is the response, whatever the application
# meant to send. Ending the request's span sends its trace.
sub finish_span ($self, $http_status = undef) {
  my $span = $self->span or return $self;
  return $self if $span->has_ended;

  $http_status = _status_of($self->response_header) // $http_status;
  # A request the client went away from keeps the status of its response
  $span->set_http_status($http_status) if $http_status;
  $span->set_status('error')           if $self->failed;
  _drop_of_ignored_status($self->_call_context->options, $span);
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

sub _status_of ($header) {
  return $header && $header->ended ? $header->http_status : undef;
}

# The session knows from the events captured whether the request failed:
# an error dropped by ignore_errors or before_send leaves it alone, as the
# protocol says. One its process died of has been sent already.
sub _end_session ($self, $context) {
  my $session = $self->session or return;
  $self->session(undef);
  guarded(sub { $context->core->end_session($session) });
  return;
}

# Names made from the path of the URL (source url) would carry ids and
# tokens: one name per user or document, and secrets sent along. Path
# segments that look like one become "*", as Sentry's clustering of URL
# names writes them; a file extension stays (e.g. "*.pdf").
sub _parameterize ($name, $source) {
  return $name if $source != Sentry::Internal::TransactionSource::URL;
  return join '/', map { parameterize_segment($_) } split m{/}, $name, -1;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::Request - The request core of the web integrations

=head1 SYNOPSIS

  # An adapter of a web framework or server
  Sentry::Instrumentation::Web::Request->in_scopes(sub ($isolation) {
    my $request = Sentry::Instrumentation::Web::Request->begin(
      data   => Sentry::Instrumentation::Web::RequestData::Foo->new(req => $req),
      name   => "GET $path",
      source => Sentry::Internal::TransactionSource::URL,
      origin => 'auto.http.foo',
    );
    my $response = eval { $app->handle($req) };
    $request->fail if !$response;
    $request->finish($response && $response->status);
    ...;    # once the response is out
    $request->release;
  });

=head1 DESCRIPTION

The server side of a request, for the adapters of web frameworks
and servers: one request in one isolation scope, its request data (see
L<Sentry::Instrumentation::Web::RequestData>) in the scope's C<request>
slot, an C<http.server> root span (whose name events get, also if it is not
recorded), and sending held back until the response is complete.

L</begin> returns the adapter's L<Sentry::Instrumentation::Web::Request::Handle>. An adapter
running inside another one (e.g. L<CGI::Application> under mod_perl) adopts
the outer request: it may rename and fail the request, names itself as the
span's origin, and its request data
replaces that of the outer adapter (frameworks parse the body, servers do
not), or only adds the body where the server's view outlives the
framework's (see L<Sentry::Instrumentation::Web::RequestData::Adopted>). When it finishes,
its application has answered: it ends the span, while its objects are
still alive for the integrations processing it. Without an HTTP status of
its own, the span gets the one the outer adapter has seen
so far (the CGI header printed under CGI or FastCGI). Ending the request
(its session, sending) stays with the outer adapter.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 current

The unfinished request of the isolation scope in effect, or undef.

=head2 in_scopes

Runs the callback in clones of the scopes in effect, or in the scopes in
effect if a request is being served there already.

=head2 begin

Starts or adopts the request and returns a handle, see L</SYNOPSIS>.

=head2 http_method

  my $method = http_method($req->method);    # e.g. GET, _OTHER

Exportable. The method as requests are named after it: upper case, one
not of RFC 9110 (or PATCH) C<_OTHER>, none C<GET>.

=head2 http_transaction_name

  my $name = http_transaction_name($method, $path);

Exportable. See L<Sentry::SDK/http_transaction_name>.

=head2 set_name

  $request->set_name('GET /users/:id', 'route');

Names the request (its span, and the events of its isolation scope),
unless it has a name of a more telling source:
C<custom> (the application's, see L<Sentry::Scope/"set_transaction_name">)
over C<route> over C<component>, C<view> and C<task> over C<url>.

=head2 set_route

  $request->set_route('/users/:id');

Sets the route the framework matched, as its path template, as
C<http.route> of the span and names the request after method and route
(source C<route>, see L</set_name>). C<begin> takes it as C<route>
instead of C<name> and C<source>.

=head2 set_function_name

  $request->set_function_name('My::App::show');

Sets the function that handled the request, fully qualified, as
C<code.function.name> of the span.

=head2 drop_span

Drops the span of a request that turns out not to need one (e.g. a static
file): it is neither ended nor sent.

=head2 fail

Marks the request as failed.

=head2 finish

  $request->finish($http_status);

Ends the request and its span, unless that has ended already; adapters
call it through their handle.

=head2 finish_span

  $request->finish_span($http_status);

Ends only the span; adapters inside another one call it through their
handle's C<finish>.

=head2 is_localhost

Whether the request came from localhost, judged once as Relay's localhost
filter judges it: by the client's address (C<X-Forwarded-For>, else
C<X-Real-IP>, else C<REMOTE_ADDR>), then the host asked for
(C<X-Forwarded-Host>, else the host of the URL or the C<Host> header). A
client a proxy passes on in C<X-Forwarded-For> is local only if its
address is: a proxy on the same host connects from and to 127.0.0.1.
Clients can set these headers, and so mark their own requests as local.
Outside of requests (scripts, jobs) nothing is from localhost. The C<sentry.is_localhost> attribute of
logs, metrics and spans
(L<default attributes|https://develop.sentry.dev/sdk/telemetry/logs/#default-attributes>).

=cut
