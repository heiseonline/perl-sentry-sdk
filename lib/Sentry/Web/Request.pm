package Sentry::Web::Request;
use Sentry::Base -base;

use Exporter                          qw(import);
use List::Util                        qw(any);
use Sentry::Logger                    qw(logger);
use Sentry::Scope                     ();
use Sentry::Tracing::Status           ();
use Sentry::Transport::Queue          ();
use Sentry::Try                       qw(try_catch);
use Sentry::Web::Request::Handle      ();
use Sentry::Web::RequestData::Adopted ();

# Its wrappers sit between the application and the code it calls: croak
# reports the application's frames, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(guarded);

has data        => undef;    # Sentry::Web::RequestData
has transaction => undef;
has failed      => 0;
has cancelled   => 0;
has finished    => 0;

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
# (hold sending until release, default 1). Returns the adapter's
# Sentry::Web::Request::Handle.
sub begin ($class, %args) {
  if (my $outer = $class->current) {
    $outer->set_name($args{name}, $args{source}) if defined $args{name};

    $outer->_adopt_data($args{data}) if $args{data};
    return Sentry::Web::Request::Handle->new(request => $outer);
  }

  my $self = $class->new(data => $args{data});

  # Persistent processes serve many requests, each is a trace of its own
  # or continues the caller's. What the process did before belongs to no
  # request.
  my $isolation = Sentry::Scope->get_isolation_scope;
  my $current   = Sentry::Scope->get_current_scope;
  $_->set_span(undef)->set_transaction_name(undef) for $isolation, $current;
  $isolation->continue_trace(_headers($args{data}))->clear_breadcrumbs;
  $isolation->last_event_id(undef);
  $isolation->request($self);
  guarded(sub {
    my $request_id = $args{data} && $args{data}->request_id;
    $isolation->set_tag(request_id => $request_id) if defined $request_id;
  });

  # Also without incoming trace: errors outside the transaction belong to
  # its trace
  my $transaction = $current->start_transaction({
    propagation_context => $isolation->propagation_context,
    name                =>
      _parameterize($args{name} // '<unlabeled transaction>', $args{source}),
    op     => 'http.server',
    source => $args{source},
  });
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

# Names the transaction once the integration knows what the request is
# about (e.g. its route). $source: how the name was made, see
# https://develop.sentry.dev/sdk/data-model/event-payloads/transaction/#transaction-annotations
# A name the application gave (source custom) is the one it groups by.
sub set_name ($self, $name, $source = undef) {
  my $transaction = $self->transaction or return $self;
  return $self if ($transaction->source // '') eq 'custom';
  $transaction->set_name(_parameterize($name, $source), $source);
  return $self;
}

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

# Ends the transaction with the HTTP status of the response, if known. Only
# the adapter that began the request calls it, through its handle.
sub finish ($self, $http_status = undef) {
  return $self if $self->finished;
  $self->finished(1);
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

# Names made from the path of the URL (source url) would carry ids and
# tokens: one name per user or document, and secrets sent along. Path
# segments that look like one become "*", as Sentry's clustering of URL
# names writes them; a file extension stays (e.g. "*.pdf").
sub _parameterize ($name, $source) {
  return $name if ($source // '') ne 'url';
  return join '/', map { _parameterize_segment($_) } split m{/}, $name, -1;
}

sub _parameterize_segment ($segment) {
  my ($stem, $extension) = $segment =~ /\A(.+?)(\.[a-z][a-z0-9]{0,4})?\z/s
    or return $segment;
  return '*' . ($extension // '') if _is_identifier($stem);
  return _is_identifier($segment) ? '*' : $segment;
}

use constant _UUID =>
  qr/\A[[:xdigit:]]{8}-(?:[[:xdigit:]]{4}-){3}[[:xdigit:]]{12}\z/;
use constant _MIN_HEX_ID     => 8;     # e.g. a commit or a short hash
use constant _MIN_TOKEN      => 20;    # random tokens, e.g. of a password reset
use constant _MIN_SLUG_WORDS => 2;     # e.g. "release-notes-2024"

sub _is_identifier ($segment) {
  return 1 if $segment =~ /\A\d+\z/ || $segment =~ _UUID;
  return 0 if $segment                                   !~ /\d/;
  return 1 if length $segment >= _MIN_HEX_ID && $segment =~ /\A[[:xdigit:]]+\z/;
  return 0 if _is_slug($segment);
  return length $segment >= _MIN_TOKEN && $segment =~ /\A[\w~.%=+-]+\z/;
}

# Words and numbers, e.g. "release-notes-2024"; random tokens mix cases
# and digits within a piece
sub _is_slug ($segment) {
  my @pieces = split /-/, $segment, -1;
  return 0 if any { !/\A(?:[a-z]+|\d+)\z/ } @pieces;
  return _MIN_SLUG_WORDS <= grep {/\A[a-z]{2,}\z/} @pieces;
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

L</begin> returns the adapter's L<Sentry::Web::Request::Handle>. An adapter
running inside another one (e.g. L<CGI::Application> under mod_perl) adopts
the outer request: it may rename and fail the request, and its request data
replaces that of the outer adapter (frameworks parse the body, servers do
not), or only adds the body where the server's view outlives the
framework's (see L<Sentry::Web::RequestData::Adopted>). Finishing and sending stay with the
outer adapter.

=head1 METHODS

=head2 current

The unfinished request of the isolation scope in effect, or undef.

=head2 in_scopes

Runs the callback in clones of the scopes in effect, or in the scopes in
effect if a request is being served there already.

=head2 begin

Starts or adopts the request and returns a handle, see L</SYNOPSIS>.

=head2 set_name

  $request->set_name('GET /users/:id', 'route');

Names the transaction, unless the application renamed it (source
C<custom>, see L<Sentry::Scope/"set_transaction_name">).

=head2 drop_transaction

Drops the transaction of a request that turns out not to need one (e.g. a
static file): it is neither finished nor sent.

=head2 fail

Marks the request as failed.

=head2 cancel

Marks the request as cancelled by the client.

=head2 finish

  $request->finish($http_status);

Ends the transaction; adapters call it through their handle.

=head2 guarded

  guarded(sub { ... });

Runs SDK code of an adapter: errors are logged, never thrown.

=cut
