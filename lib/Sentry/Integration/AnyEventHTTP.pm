package Sentry::Integration::AnyEventHTTP;
use Sentry::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(weaken);
use Sentry::Scope         ();
use Sentry::Try           qw(try_catch);

sub origin ($self) {'auto.http.anyevent_http'}

use constant {

  # AnyEvent::HTTP's statuses of requests that failed without a complete
  # response (connection, TLS, body, a garbled URL), with its reason
  _INTERNAL_STATUS => qr/\A59[0-9]\z/,

  # on_header or on_body of the application returned false
  _CANCELLED_STATUS => 598,

  # Recorded for a request whose http_request died
  _FAILED => { Status => 599 },
};

# The request behind the headers, by the copy the SDK passed: AnyEvent::HTTP
# passes the arguments on to the requests it makes itself (redirects, the
# retry of a closed keep-alive connection)
fieldhash my %Request;

# Ends the request as cancelled once the guard AnyEvent::HTTP returned is
# gone, as it then cancels the request
fieldhash my %On_cancel;

sub install ($self) {
  $self->patch(
    'AnyEvent::HTTP', 'AnyEvent::HTTP', 'http_request', \&_http_request,

    # http_get, http_post and http_head call it by name, the application
    # also by the copy it imported
    imported => 1,
  );
  return;
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(['AnyEvent::Util', 'guard']);
}

# http_request($method, $url, key => value, ..., $cb): other arguments fail
# in AnyEvent::HTTP, as without the SDK
sub _http_request ($integration, $orig, @args) {
  my ($method, $url, @options) = @args;
  my $cb = pop @options;
  return $orig->(@args) if !defined $cb || @options % 2;
  my %options = @options;
  my $headers = $options{headers};
  return $orig->(@args) if defined $headers && ref $headers ne 'HASH';

  # A redirect or retry: part of the request that made it. AnyEvent::HTTP
  # makes it from callbacks of its handle, which may run in other scopes:
  # without span, the trace headers come from the request's.
  if (my $request = $headers && $Request{$headers}) {
    Sentry::Integration::Base::guarded(sub {
      $request->{in_scopes}
        ->(sub { $integration->_propagate($request, $url, $headers) });
    });
    return $orig->(@args);
  }

  my $copy
    = Sentry::Integration::Base::guarded(
      sub { $integration->_start($method, $url, $headers) })
    or return $orig->(@args);
  my $request = $Request{$copy};
  my @call    = (
    $method, $url, @options,
    headers => $copy,
    $integration->_on_response($request, $cb),
  );

  # Without a guard to hold, AnyEvent::HTTP returns none: a guard dropped
  # right away would cancel the request
  my $want = wantarray;
  my @result;
  try_catch(
    sub {
      if    ($want)         { @result = $orig->(@call) }
      elsif (defined $want) { $result[0] = $orig->(@call) }
      else                  { $orig->(@call) }
    },
    sub ($error) {
      Sentry::Integration::Base::guarded(
        sub { $integration->_record($request, _FAILED) });
      die $error;
    }
  );
  return if !defined $want;
  Sentry::Integration::Base::guarded(
    sub { $integration->_cancel_with($request, $result[0]) });
  return $want ? @result : $result[0];
}

# Starts the span and returns the copy of the headers that carries the
# trace headers, by which the request is found
sub _start ($self, $method, $url, $headers) {
  $method = uc $method;
  my $data   = $self->http_request_data($method, $url);
  my $parent = $self->tracing && Sentry::Scope->get_active_span;
  my $span   = $parent        && $parent->start_child({
    op          => 'http.client',
    origin      => $self->origin,
    description => "$method $data->{url}",
    data        => $data,
  });

  # Whatever the application changes in its hash later, the requests of the
  # chain start from the headers it passed
  my $request = {
    span      => $span,
    data      => $data,
    headers   => { ($headers // {})->%* },
    in_scopes => Sentry::Scope->bind_scopes(sub ($code) {
      $code->();
    }),
  };
  my $copy = {};
  $self->_propagate($request, $url, $copy);
  $Request{$copy} = $request;
  return $copy;
}

# The application's headers in $copy, with the trace headers if $url matches
# trace_propagation_targets. Names are case-insensitive.
sub _propagate ($self, $request, $url, $copy) {
  $copy->%* = $request->{headers}->%*;
  $self->propagate_trace(
    $request->{span},
    $url,
    sub ($name, @value) {
      my @given = grep { lc eq $name } keys $copy->%*;
      if (!@value) { return @given ? $copy->{ $given[0] } : undef }
      delete $copy->@{@given};
      $copy->{$name} = $value[0];
    }
  );
  return;
}

# The callback of the application, recording the response first. It runs
# in the scopes of the request, wherever AnyEvent::HTTP calls it from.
sub _on_response ($self, $request, $cb) {
  return Sentry::Scope->bind_scopes(sub (@response) {
    Sentry::Integration::Base::guarded(
      sub { $self->_record($request, $response[1]) });
    return $cb->(@response);
  });
}

sub _cancel_with ($self, $request, $guard) {
  return if $request->{done} || !ref $guard;
  my $on_cancel = Sentry::Scope->bind_scopes(sub {
    return if ${^GLOBAL_PHASE} eq 'DESTRUCT';
    Sentry::Integration::Base::guarded(sub { $self->_record($request) });
  });
  $On_cancel{$guard} = AnyEvent::Util::guard(\&$on_cancel);

  # A guard held after the response must not hold the request's scopes
  weaken($request->{guard} = $guard);
  return;
}

# Records the response, or a cancelled request without one
sub _record ($self, $request, $headers = undef) {
  return if $request->{done};
  $request->{done} = !!1;
  delete $On_cancel{ $request->{guard} } if $request->{guard};

  my ($span, $data) = $request->@{qw(span data)};
  my $status
    = $headers && !_is_internal_error($headers) ? $headers->{Status} : undef;

  if ($span) {
    if ($status) {
      $span->set_http_status($status);
      my $length = $headers->{'content-length'};
      $span->set_data('http.response_content_length' => 0+ $length)
        if defined $length && $length =~ /\A[0-9]+\z/;
    } else {
      $span->status(_failure($headers));
    }
    $span->finish;
  }

  $self->add_breadcrumb({
    type     => 'http',
    category => 'http',
    data     => {
      $data->%*, $status ? ('http.response.status_code' => 0+ $status) : (),
    },
  })
    if $self->breadcrumbs;
  return;
}

# The span status of a request without response
sub _failure ($headers) {
  return !$headers
    || $headers->{Status} == _CANCELLED_STATUS ? 'cancelled' : 'internal_error';
}

# AnyEvent::HTTP's own statuses come without a response (no HTTPVersion),
# or replace that of an incomplete one (OrigStatus); a server may answer
# with 59x itself
sub _is_internal_error ($headers) {
  return ($headers->{Status} // '') =~ _INTERNAL_STATUS
    && (!defined $headers->{HTTPVersion} || defined $headers->{OrigStatus});
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::AnyEventHTTP - Spans and breadcrumbs for AnyEvent::HTTP

=head1 DESCRIPTION

Enabled by default. Records every request the application sends with
L<AnyEvent::HTTP> (C<http_request>, C<http_get>, C<http_post>,
C<http_head>) as span (op C<http.client>) and breadcrumb (category
C<http>), like L<Sentry::Integration::HttpTiny>; sentry-python's aiohttp
client integration does the same. The span starts with the call and ends
when the response arrives, before the application's callback runs; that
callback runs in the scopes of the call (see L<Sentry::SDK/"SCOPES">), so
requests made in it are children of the same span. Credentials in URLs are
filtered. The span gets C<http.response_content_length> from the
C<Content-Length> of the response.

A request whose redirects AnyEvent::HTTP follows is one span, with the
status of the last response. A request that fails without a complete
response (AnyEvent::HTTP's statuses 595 to 597 and 599: connection, TLS,
body, a garbled URL) gets the span status C<internal_error> and no status
code. A request the application cancels gets the span status
C<cancelled>: by dropping the guard C<http_request> returned, or by
returning false from C<on_header> or C<on_body> (status 598).

Adds the C<sentry-trace> and C<baggage> headers (see
L<Sentry::SDK/"trace_propagation_targets">) to each request of a redirect
chain whose URL matches, keeping C<baggage> entries of other vendors. The
headers are added to a copy: the application's hash keeps its headers.

Failed requests are no events, as in sentry-python's HTTP client
integrations.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">. The application's copies of
C<http_request> imported before L<Sentry::SDK/"init"> are wrapped, too.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">: relies on
C<guard> of L<AnyEvent::Util>.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.anyevent_http>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
