package Sentry::Instrumentation::Web::Request;
use Sentry::Internal::Base -base;

use Exporter                                        qw(import);
use Scalar::Util                                    qw(weaken);
use Sentry::Instrumentation                         qw(guarded);
use Sentry::Instrumentation::Web::Request::Capture  ();
use Sentry::Instrumentation::Web::Request::Handle   ();
use Sentry::Instrumentation::Web::Request::RootSpan ();
use Sentry::Instrumentation::Web::Request::Session  ();
use Sentry::Internal::CallContext                   ();
use Sentry::Internal::CallContext::Epoch            ();
use Sentry::Internal::Init                          ();
use Sentry::Internal::Parameterize                  qw(parameterize_segment);
use Sentry::Internal::Runtime                       ();
use Sentry::Internal::TransactionSource             ();
use Sentry::Internal::Transport::Queue              ();
use Sentry::Scope                                   ();

# Its wrappers sit between the application and the code it calls: croak
# reports the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(http_method http_transaction_name);

# One request in one isolation scope, from its begin to its end. What the
# SDK reads of it, its root span and its session are parts of their own
# (Sentry::Instrumentation::Web::Request::Capture, ::RootSpan, ::Session);
# this coordinates them with the scopes and the client.

# A Sentry::Instrumentation::Web::RequestData, given to new: moves into
# the capture, which a framework adopting the request replaces
has data => (is => 'ro');

has _capture => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Instrumentation::Web::Request::Capture->of(delete $self->{data});
  }
);
has _root_span => (
  is      => 'lazy',
  default => sub { Sentry::Instrumentation::Web::Request::RootSpan->new }
);
has _session => (is => 'ro');    # none if none started, see ::Session

has failed   => (is => 'ro', default => !!0);
has finished => (is => 'ro', default => !!0);

# Whether the server sends what is due while it waits for requests (see
# send_due of the client core), as Mojolicious' loop does
has sends_due_while_waiting => (default => !!0);

# Of servers that read the HTTP status from the CGI header the application
# prints (CGI, FastCGI): the status a nested adapter falls back to
has 'response_header';           # Sentry::Instrumentation::Web::CGIHeader

# The isolation scope of the request, which holds the request: weakly
has _isolation => (is => 'ro');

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
has _awaits_client => (is => 'ro', default => !!0);

sub data ($self) { $self->_capture->data }
sub span ($self) { $self->_root_span->span }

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
    $outer->_adopt(%args);
    return Sentry::Instrumentation::Web::Request::Handle->new(
      request => $outer);
  }

  my $self = $class->new(
    data                    => $args{data},
    response_header         => $args{response_header},
    sends_due_while_waiting => !!$args{sends_due_while_waiting},
  );
  $self->_begin(\%args);

  # The hold stays with the adapter: the scope and the span refer to each
  # other until the span ends, and an abandoned request must not hold
  # sending back for the rest of the process
  return Sentry::Instrumentation::Web::Request::Handle->new(
    request => $self,
    owner   => !!1,
    ($args{hold} // 1)
    ? (_hold => Sentry::Internal::Transport::Queue->hold)
    : (),
  );
}

# An adapter inside another one: the framework handles the request, which
# it may name, and its origin is the span's, not the server's
sub _adopt ($self, %args) {
  if    (defined $args{route}) { $self->set_route($args{route}) }
  elsif (defined $args{name})  { $self->set_name($args{name}, $args{source}) }

  $self->_root_span->set_attribute('sentry.origin' => $args{origin})
    if defined $args{origin};
  $self->_adopt_data($args{data}) if $args{data};
  return;
}

sub _begin ($self, $args) {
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
  $isolation->clear_breadcrumbs->forget_last_event_id->start_unit_of_work(
    request => $self,
    session => undef
  );
  weaken($self->{_isolation} = $isolation);
  $self->{_session}
    = Sentry::Instrumentation::Web::Request::Session->start($context,
      $isolation);

  if   ($has_client) { $self->_read_trace_and_id }
  else               { $self->{_awaits_client} = !!1 }

  # Events of a request whose span is not recorded get its name, too
  my $route = $args->{route};
  my $source
    = defined $route
    ? Sentry::Internal::TransactionSource::ROUTE
    : Sentry::Internal::TransactionSource->of($args->{source});
  my $name = _parameterize(
    defined $route
    ? http_transaction_name($self->_capture->method, $route)
    : $args->{name} // '<unlabeled request>',
    $source
  );
  $isolation->adopt_transaction_name($name, $source);

  $self->{_root_span} = Sentry::Instrumentation::Web::Request::RootSpan->start(
    $context,
    $self->_capture,
    {
      isolation => $isolation,
      current   => $current,
      name      => $name,
      source    => $source,
      route     => $route,
      origin    => $args->{origin} // 'auto.http',
    }
  );
  return;
}

# Sentry::SDK->init made a client: the request in effect began without,
# and gets what needed one, as if it had had it from its start. Its span
# stays one that records nothing: the client came after the request began.
Sentry::Internal::Init->on_client(sub ($) { _adopt_client() });

sub _adopt_client () {
  my $self = __PACKAGE__->current or return;
  return if !$self->_awaits_client;
  $self->{_awaits_client} = !!0;
  my $isolation = $self->_isolation or return;
  guarded(sub {
    $self->_read_trace_and_id;
    $self->_root_span->join_trace($isolation->propagation_context);
  });
  return;
}

# The incoming trace, and the id of the request its events are tagged with
sub _read_trace_and_id ($self) {
  my $isolation = $self->_isolation;
  $isolation->continue_trace($self->_capture->headers);
  guarded(sub {
    my $request_id = $self->_capture->request_id;
    $isolation->set_tag(request_id => $request_id) if defined $request_id;
  });
  return;
}

# Frameworks parse the body, which servers leave to them, see
# Sentry::Instrumentation::Web::Request::Capture
sub _adopt_data ($self, $framework) {
  my $before = $self->_capture;
  my $after  = $self->{_capture} = $before->adopting($framework);
  $self->_root_span->describe_anew($before, $after,
    $self->_call_context->options)
    if $before->is_replaced_by_frameworks;
  return $self;
}

# Whether the request came from localhost, see
# Sentry::Instrumentation::Web::Request::Capture
sub is_localhost ($self) {
  return $self->_capture->is_localhost;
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
  my $renamed = $self->_rename($name, $source);
  $self->_root_span->ignore_if_matched($self->_call_context)
    if $renamed && $source == Sentry::Internal::TransactionSource::ROUTE;
  return $self;
}

# Whether the span was renamed. $source: a
# Sentry::Internal::TransactionSource
sub _rename ($self, $name, $source) {
  my $isolation = $self->_isolation // Sentry::Scope->get_isolation_scope;
  my $current   = Sentry::Internal::TransactionSource->parse(
    $isolation->transaction_source);
  return !!0 if $current && $current->outranks($source);
  $isolation->adopt_transaction_name(_parameterize($name, $source), $source);
  return !!$self->_root_span->set_name($isolation->transaction_name, $source);
}

# The route the framework matched, as its path template (e.g. /users/:id):
# the span's http.route, and the name of the request after method and route
# unless it has a more telling one. ignore_spans sees the route also when
# the application's name stays.
sub set_route ($self, $route) {
  $self->_rename(http_transaction_name($self->_capture->method, $route),
    Sentry::Internal::TransactionSource::ROUTE);
  $self->_root_span->set_attribute('http.route' => $route)
    ->ignore_if_matched($self->_call_context);
  return $self;
}

# The function that handled the request (e.g. My::App::show), as the
# framework called it: http.server spans carry it as code.function.name
sub set_function_name ($self, $name) {
  $self->_root_span->set_attribute('code.function.name' => $name);
  return $self;
}

# For requests that turn out not to need one, e.g. static files: the span
# is neither ended nor sent
sub drop_span ($self) {
  $self->_root_span->drop;
  return $self;
}

# A failed request ends with status error, whatever its HTTP status
sub fail ($self) {
  $self->{failed} = !!1;
  return $self;
}

# Ends the request with the HTTP status of the response, if known. Only
# the adapter that began the request calls it, through its handle.
sub finish ($self, $http_status = undef) {
  return $self if $self->finished;
  $self->{finished} = !!1;
  my $context = $self->_call_context;
  $self->{_session}->end($context) if $self->{_session};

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
  my $header = $self->response_header;
  $self->_root_span->finish(
    $self->_call_context->options,
    ($header && $header->ended ? $header->http_status : undef)
      // $http_status,
    $self->failed
  );
  return $self;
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

Its parts are internal: what the SDK reads of the request
(C<Sentry::Instrumentation::Web::Request::Capture>), its root span
(C<Sentry::Instrumentation::Web::Request::RootSpan>) and its release
health session (C<Sentry::Instrumentation::Web::Request::Session>).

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
