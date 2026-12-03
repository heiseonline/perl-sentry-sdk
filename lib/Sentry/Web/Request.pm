package Sentry::Web::Request;
use Sentry::Base -base;

use Exporter                 qw(import);
use Sentry::Logger           qw(logger);
use Sentry::Scope            ();
use Sentry::Tracing::Status  ();
use Sentry::Transport::Queue ();
use Sentry::Try              qw(try_catch);

# Its wrappers sit between the application and the code it calls: croak and
# confess report the application's frames, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(guarded);

has data        => undef;    # Sentry::Web::RequestData
has transaction => undef;
has failed      => 0;
has cancelled   => 0;
has finished    => 0;

# The request of the adapter this one is nested in (e.g. a CGI::Application
# under mod_perl): it shares its transaction, but only the outer adapter
# finishes it and sends
has outer => undef;
has _hold => undef;

# The HTTP status a nested adapter saw, for servers that do not know it
# (FastCGI)
has nested_http_status => undef;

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
# adopts the one already started there. %args: data, name, source, and hold
# (hold sending until release, default 1).
sub begin ($class, %args) {
  if (my $outer = $class->current) {
    $outer->set_name($args{name}, $args{source}) if defined $args{name};
    return $class->new(
      outer       => $outer,
      data        => $outer->data,
      transaction => $outer->transaction,
    );
  }

  my $self = $class->new(data => $args{data});
  $self->_hold(Sentry::Transport::Queue->hold) if $args{hold} // 1;

  # Persistent processes serve many requests, each is a trace of its own.
  # What the process did before belongs to no request.
  my $isolation = Sentry::Scope->get_isolation_scope;
  my $current   = Sentry::Scope->get_current_scope;
  $_->set_span(undef)->set_transaction_name(undef) for $isolation, $current;
  $isolation->set_new_propagation_context->clear_breadcrumbs;
  $isolation->last_event_id(undef);
  $isolation->request($self);
  guarded(sub {
    my $request_id = $args{data} && $args{data}->request_id;
    $isolation->set_tag(request_id => $request_id) if defined $request_id;
  });

  my $transaction = $current->start_transaction({
    name   => $args{name} // '<unlabeled transaction>',
    op     => 'http.server',
    source => $args{source},
  });
  $self->transaction($transaction);
  $current->set_transaction_name($transaction->name)->set_span($transaction);
  return $self;
}

# Names the transaction once the application knows what the request is
# about (e.g. its route). $source: how the name was made, see
# https://develop.sentry.dev/sdk/data-model/event-payloads/transaction/#transaction-annotations
sub set_name ($self, $name, $source = undef) {
  my $transaction = $self->transaction or return $self;
  $transaction->name($name)->source($source);

  my $current = Sentry::Scope->get_current_scope;
  $current->set_transaction_name($name)
    if ($current->span // 0) == $transaction;
  return $self;
}

# A failed request ends with internal_error, whatever its HTTP status
sub fail ($self) {
  $self->failed(1);
  $self->outer->fail if $self->outer;
  return $self;
}

# The client went away before the response was complete: no error of the
# application, but the transaction did not end as its status says
sub cancel ($self) {
  $self->cancelled(1);
  $self->outer->cancel if $self->outer;
  return $self;
}

# Ends the transaction with the HTTP status of the response, if known.
# Nested adapters only leave the request, and their status for servers that
# do not know it.
sub finish ($self, $http_status = undef) {
  return $self if $self->finished;
  $self->finished(1);
  if ($self->outer) {
    $self->outer->nested_http_status($http_status) if $http_status;
    return $self;
  }
  $http_status //= $self->nested_http_status;

  my $transaction = $self->transaction or return $self;
  $transaction->set_http_status($http_status) if $http_status;
  if ($self->failed) {
    $transaction->status(Sentry::Tracing::Status->InternalError);
  } elsif ($self->cancelled) {
    $transaction->status(Sentry::Tracing::Status->Cancelled);
  }
  $transaction->finish;
  return $self;
}

# Sends what was held back during the request. Call it when the response
# is complete.
sub release ($self) {
  my $hold = $self->_hold or return $self;
  $self->_hold(undef);
  $hold->release;
  return $self;
}

# For a request that ends with an exception: whoever catches it still has to
# answer (e.g. print the error page), which must not wait for Sentry. The
# events go with the next release, flush or at exit.
sub release_later ($self) {
  my $hold = $self->_hold or return $self;
  $self->_hold(undef);
  $hold->release_later;
  return $self;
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

An adapter running inside another one (e.g. L<CGI::Application> under
mod_perl) adopts the outer request: L</begin> returns a request sharing its
transaction, which it may rename and L</fail>, while L</finish> and
L</release> leave the outer request to the outer adapter.

=head1 METHODS

=head2 current

The unfinished request of the isolation scope in effect, or undef.

=head2 in_scopes

Runs the callback in clones of the scopes in effect, or in the scopes in
effect if a request is being served there already.

=head2 begin

Starts or adopts the request, see L</SYNOPSIS>.

=head2 set_name

  $request->set_name('GET /users/:id', 'route');

=head2 fail

Marks the request, and the one it is nested in, as failed.

=head2 cancel

Marks the request, and the one it is nested in, as cancelled by the client;
its transaction ends with status C<cancelled> unless it failed.

=head2 finish

  $request->finish($http_status);

=head2 release

Sends the events held back during the request.

=head2 release_later

Ends the hold without sending, for requests ending with an exception: the
events go with the next release, flush or at exit.

=head2 guarded

  guarded(sub { ... });

Runs SDK code of an adapter: errors are logged, never thrown.

=cut
