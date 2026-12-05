package Sentry::Web::Request;
use Sentry::Base -base;

use Exporter                          qw(import);
use Sentry::Logger                    qw(logger);
use Sentry::Runtime                   ();
use Sentry::Scope                     ();
use Sentry::Session                   qw(REQUEST);
use Sentry::Tracing::Status           ();
use Sentry::Transport::Queue          ();
use Sentry::Try                       qw(try_catch);
use Sentry::Util                      qw(parameterize_segment);
use Sentry::Web::Request::Handle      ();
use Sentry::Web::RequestData::Adopted ();

# Its wrappers sit between the application and the code it calls: croak
# reports the application's frames, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(guarded http_transaction_name);

has data        => undef;    # Sentry::Web::RequestData
has transaction => undef;
has session     => undef;    # of release health
has failed      => 0;
has cancelled   => 0;
has finished    => 0;

# Of servers that read the HTTP status from the CGI header the application
# prints (CGI, FastCGI): the status a nested adapter falls back to
has response_header => undef;    # Sentry::Web::CGIHeader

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
# adopts the one already started there. %args: data, name, source, origin
# (of the transaction), response_header and hold (hold sending until
# release, default 1). Returns the adapter's Sentry::Web::Request::Handle.
sub begin ($class, %args) {
  if (my $outer = $class->current) {
    $outer->set_name($args{name}, $args{source}) if defined $args{name};

    # The framework handles the request, as sentry-python's Django
    # integration names itself although the WSGI middleware started it
    $outer->transaction->origin($args{origin})
      if defined $args{origin} && $outer->transaction;

    $outer->_adopt_data($args{data}) if $args{data};
    return Sentry::Web::Request::Handle->new(request => $outer);
  }

  my $self = $class->new(
    data            => $args{data},
    response_header => $args{response_header},
  );
  Sentry::Runtime->runs_web_application;

  # Persistent processes serve many requests, each is a trace of its own
  # or continues the caller's. What the process did before belongs to no
  # request.
  my $isolation = Sentry::Scope->get_isolation_scope;
  my $current   = Sentry::Scope->get_current_scope;
  $_->set_span(undef)->set_transaction_name(undef) for $isolation, $current;
  $isolation->continue_trace(_headers($args{data}))->clear_breadcrumbs;
  $isolation->last_event_id(undef);
  $isolation->request($self);
  $self->session(_start_session($isolation));
  guarded(sub {
    my $request_id = $args{data} && $args{data}->request_id;
    $isolation->set_tag(request_id => $request_id) if defined $request_id;
  });

  # Also without incoming trace: errors outside the transaction belong to
  # its trace
  my $transaction = $current->start_transaction(
    {
      propagation_context => $isolation->propagation_context,
      name                =>
        _parameterize($args{name} // '<unlabeled transaction>', $args{source}),
      op     => 'http.server',
      source => $args{source},
      origin => $args{origin} // 'auto.http',
    },
    _sampling_context($args{data})
  );
  $self->transaction($transaction);
  $current->set_span($transaction);

  # The hold stays with the adapter: the scope and the transaction refer to
  # each other until the transaction ends, and an abandoned request must not
  # hold sending back for the rest of the process
  return Sentry::Web::Request::Handle->new(
    request => $self,
    owner   => 1,
    ($args{hold} // 1) ? (_hold => Sentry::Transport::Queue->hold) : (),
  );
}

# Like sentry-python's track_session of its WSGI middleware. Without one,
# the errors of the request would count for the session of the process.
sub _start_session ($isolation) {
  my $client = Sentry::Scope->get_client;
  $isolation->session(undef);
  return undef if !$client->get_options->{auto_session_tracking};
  return try_catch(
    sub { $client->start_session($isolation, REQUEST) },
    sub ($error) {
      logger->error("Sentry::SDK failed to start a session: $error");
      return undef;
    }
  );
}

# For traces_sampler, which may sample by URL or header, like the WSGI
# environ sentry-python passes. Unscrubbed: it stays in the process. Only
# made for a sampler, as reading the request costs.
sub _sampling_context ($data) {
  return undef
    if !$data || !Sentry::Scope->get_client->get_options->{traces_sampler};
  return guarded(sub {
    return {
      request => {
        method  => $data->method,
        url     => $data->url,
        headers => _headers($data),
      }
    };
  });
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
  return $self->data(
    $server && $server->outlives_frameworks
    ? Sentry::Web::RequestData::Adopted->new(
      server    => $server,
      framework => $framework
      )
    : $framework
  );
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
  return _http_method($method) . " $target";
}

sub _http_method ($method) {
  return 'GET' if !length($method // '');
  my $known = uc $method;
  return _KNOWN_METHODS->{$known} ? $known : '_OTHER';
}

# Names the transaction once the integration knows what the request is
# about (e.g. its route). $source: how the name was made, see
# https://develop.sentry.dev/sdk/data-model/event-payloads/transaction/#transaction-annotations
# Integrations nest (server, router, framework) and each knows the request
# better than the URL: a less telling name does not replace a more telling
# one, and the one the application gave (custom) is the one it groups by.
sub set_name ($self, $name, $source) {
  my $transaction = $self->transaction or return $self;
  return $self if _rank($transaction->source) > _rank($source);
  $transaction->set_name(_parameterize($name, $source), $source);
  return $self;
}

use constant _RANK_OF_SOURCE =>
  { url => 1, task => 2, component => 2, view => 2, route => 3, custom => 4 };

sub _rank ($source) { return _RANK_OF_SOURCE->{ $source // '' } // 0 }

# For requests that turn out not to need one, e.g. static files: the
# transaction is neither finished nor sent
sub drop_transaction ($self) {
  my $transaction = $self->transaction or return $self;
  $self->transaction(undef);

  my $current = Sentry::Scope->get_current_scope;
  $current->set_span(undef) if ($current->span // 0) == $transaction;
  return $self;
}

# A failed request ends with internal_error, whatever its HTTP status
sub fail ($self) { return $self->failed(1) }

# The client went away before the response was complete: no error of the
# application, but the transaction did not end as its status says
sub cancel ($self) { return $self->cancelled(1) }

# Ends the request with the HTTP status of the response, if known. Only
# the adapter that began the request calls it, through its handle.
sub finish ($self, $http_status = undef) {
  return $self if $self->finished;
  $self->finished(1);
  $self->_end_session;

  # With the request's events, after the response, instead of whenever the
  # next log comes: a worker may wait long for its next request
  guarded(sub { Sentry::Scope->get_client->send_buffered });
  return $self->finish_transaction($http_status);
}

# An adapter inside another one ends the transaction once its application
# has answered: before_send and event processors still have the
# application's objects (e.g. closures over a weakened CGI::Application),
# which are gone when the outer adapter ends the request. What the outer
# one learns later (e.g. mod_perl's aborted connection) and spans after
# that no longer reach the transaction. The CGI header the server has seen
# is the response, whatever the application meant to send.
sub finish_transaction ($self, $http_status = undef) {
  my $transaction = $self->transaction or return $self;
  return $self if defined $transaction->timestamp;

  $http_status = _status_of($self->response_header) // $http_status;
  $transaction->set_http_status($http_status) if $http_status;
  if ($self->failed) {
    $transaction->status(Sentry::Tracing::Status->InternalError);
  } elsif ($self->cancelled) {
    $transaction->status(Sentry::Tracing::Status->Cancelled);
  }
  $transaction->finish;
  return $self;
}

sub _status_of ($header) {
  return $header && $header->ended ? $header->http_status : undef;
}

# A failed request crashed by the unhandled error captured, as in
# sentry-python: an error dropped by ignore_errors or before_send leaves
# the session alone, as the protocol says
sub _end_session ($self) {
  my $session = $self->session or return;
  $self->session(undef);
  guarded(sub { Sentry::Scope->get_client->end_session($session) });
  return;
}

# Names made from the path of the URL (source url) would carry ids and
# tokens: one name per user or document, and secrets sent along. Path
# segments that look like one become "*", as Sentry's clustering of URL
# names writes them; a file extension stays (e.g. "*.pdf").
sub _parameterize ($name, $source) {
  return $name if ($source // '') ne 'url';
  return join '/', map { parameterize_segment($_) } split m{/}, $name, -1;
}

# A failing SDK must not change what the application does
sub guarded ($cb) {
  try_catch($cb, sub ($error) { logger->error("Sentry::SDK failed: $error") });
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Web::Request - Internal: the request core of the web integrations

=head1 SYNOPSIS

  # An adapter of a web framework or server
  Sentry::Web::Request->in_scopes(sub ($isolation) {
    my $request = Sentry::Web::Request->begin(
      data   => Sentry::Web::RequestData::Foo->new(req => $req),
      name   => "GET $path",
      source => 'url',
      origin => 'auto.http.foo',
    );
    my $response = eval { $app->handle($req) };
    $request->fail if !$response;
    $request->finish($response && $response->status);
    ...;    # once the response is out
    $request->release;
  });

=head1 DESCRIPTION

Internal. What the official SDKs do in their WSGI or Rack middleware, for
the adapters of web frameworks and servers: one request in one isolation
scope, its request data (see L<Sentry::Web::RequestData>) in the scope's
C<request> slot, an C<http.server> transaction, and sending held back until
the response is complete.

L</begin> returns the adapter's L<Sentry::Web::Request::Handle>. An adapter
running inside another one (e.g. L<CGI::Application> under mod_perl) adopts
the outer request: it may rename and fail the request, names itself as the
transaction's origin, and its request data
replaces that of the outer adapter (frameworks parse the body, servers do
not), or only adds the body where the server's view outlives the
framework's (see L<Sentry::Web::RequestData::Adopted>). When it finishes,
its application has answered: it ends the transaction, while its objects
are still alive for C<before_send> and event processors. Without an HTTP
status of its own, the transaction gets the one the outer adapter has seen
so far (the CGI header printed under CGI or FastCGI). Ending the request
(its session, sending) stays with the outer adapter.

=head1 METHODS

=head2 current

The unfinished request of the isolation scope in effect, or undef.

=head2 in_scopes

Runs the callback in clones of the scopes in effect, or in the scopes in
effect if a request is being served there already.

=head2 begin

Starts or adopts the request and returns a handle, see L</SYNOPSIS>.

=head2 http_transaction_name

  my $name = http_transaction_name($method, $path);

Exportable. See L<Sentry::SDK/http_transaction_name>.

=head2 set_name

  $request->set_name('GET /users/:id', 'route');

Names the transaction, unless it has a name of a more telling source:
C<custom> (the application's, see L<Sentry::Scope/"set_transaction_name">)
over C<route> over C<component>, C<view> and C<task> over C<url>.

=head2 drop_transaction

Drops the transaction of a request that turns out not to need one (e.g. a
static file): it is neither finished nor sent.

=head2 fail

Marks the request as failed.

=head2 cancel

Marks the request as cancelled by the client.

=head2 finish

  $request->finish($http_status);

Ends the request and its transaction, unless that has ended already;
adapters call it through their handle.

=head2 finish_transaction

  $request->finish_transaction($http_status);

Ends only the transaction; adapters inside another one call it through
their handle's C<finish>.

=head2 guarded

  guarded(sub { ... });

Runs SDK code of an adapter: errors are logged, never thrown.

=cut
