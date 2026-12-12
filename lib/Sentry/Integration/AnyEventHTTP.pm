package Sentry::Integration::AnyEventHTTP;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(weaken);
use Sentry::Internal::HttpStatus
  qw(CLIENT_CANCELLED CLIENT_FAILED CLIENT_STATUS);
use Sentry::Instrumentation      qw(guarded);
use Sentry::Scope::Context       ();
use Sentry::Internal::SpanStatus ();

sub origin ($self) {'auto.http.anyevent_http'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

# Recorded for a request whose http_request died
use constant _FAILED => { Status => CLIENT_FAILED };

# The request behind the headers, by the copy the SDK passed: AnyEvent::HTTP
# passes the arguments on to the requests it makes itself (redirects, the
# retry of a closed keep-alive connection)
fieldhash my %Request;

# Ends the request's span once the guard AnyEvent::HTTP returned is gone,
# as it then cancels the request
fieldhash my %On_cancel;

sub install ($self) {
  $self->patch(
    'AnyEvent::HTTP',
    'AnyEvent::HTTP',
    'http_request',
    {
      before    => \&_start_request,
      arguments => \&_recorded_call,
      after     => \&_sent,
      finally   => \&_unrecorded,
    },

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
sub _start_request ($integration, $context, @args) {
  my ($method, $url, @options) = @args;
  my $cb = pop @options;
  return if !defined $cb || @options % 2;
  my %options = @options;
  my $headers = $options{headers};
  my $http    = $integration->instrumentation($context);
  return
    if defined $headers && ref $headers ne 'HASH'
    || $http->is_to_sentry($url, $headers);

  # A redirect or retry: part of the request that made it. AnyEvent::HTTP
  # makes it from callbacks of its handle, which may run in other scopes:
  # without span, the trace headers come from the request's, under the
  # options of its call.
  if (my $request = $headers && $Request{$headers}) {
    $request->{in_scopes}->(sub { _propagate($request, $url, $headers) });
    return;
  }

  my $copy    = _start($http, $method, $url, $headers);
  my $request = $Request{$copy};
  return {
    request   => $request,
    arguments =>
      [$method, $url, @options, headers => $copy, _on_response($request, $cb)],
  };
}

sub _recorded_call ($integration, $context, $state, @) {
  return $state->{arguments}->@*;
}

# Without a guard to hold, AnyEvent::HTTP returns none: a guard dropped
# right away would cancel the request
sub _sent ($integration, $context, $state, $outcome) {
  return if !$outcome->has_replaced_arguments;
  my $request = $state->{request};
  _record($request, _FAILED) if $outcome->has_failed;
  _cancel_with($request, $outcome->value)
    if $outcome->has_returned && defined $outcome->want;
  return;
}

# Sent without the SDK's callback, which would have ended the span
sub _unrecorded ($integration, $context, $state, $outcome) {
  return if $outcome->has_replaced_arguments;
  my $span = $state->{request}{span};
  $span->end if $span;
  return;
}

# Starts the span and returns the copy of the headers that carries the
# trace headers, by which the request is found. The response arrives later:
# the request keeps the instrumentation of its call.
sub _start ($http, $method, $url, $headers) {
  my $recorded = $http->request(uc $method, $url, asynchronous => 1);
  my $parent   = $http->parent_span;
  my $span     = $parent
    && $http->start_child_span($parent, sub { $recorded->span_context });

  # Whatever the application changes in its hash later, the requests of the
  # chain start from the headers it passed
  my $request = {
    http      => $http,
    span      => $span,
    recorded  => $recorded,
    method    => $method,
    url       => $url,
    headers   => { ($headers // {})->%* },
    in_scopes => Sentry::Scope::Context->bind(sub ($code) {
      $code->();
    }),
  };
  my $copy = {};
  _propagate($request, $url, $copy);
  $Request{$copy} = $request;
  return $copy;
}

# The application's headers in $copy, with the trace headers if $url matches
# trace_propagation_targets. Names are case-insensitive.
sub _propagate ($request, $url, $copy) {
  $copy->%* = $request->{headers}->%*;
  $request->{http}->propagate_trace(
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
sub _on_response ($request, $cb) {
  return Sentry::Scope::Context->bind(sub (@response) {
    guarded(sub { _record($request, $response[1], \@response) });
    return $cb->(@response);
  });
}

sub _cancel_with ($request, $guard) {
  return if $request->{done} || !ref $guard;
  my $on_cancel = Sentry::Scope::Context->bind(sub {
    return if ${^GLOBAL_PHASE} eq 'DESTRUCT';
    guarded(sub { _record($request) });
  });
  $On_cancel{$guard} = AnyEvent::Util::guard(\&$on_cancel);

  # A guard held after the response must not hold the request's scopes
  weaken($request->{guard} = $guard);
  return;
}

# Records the response ($body and \%headers as the callback gets them), or
# a cancelled request without one
sub _record ($request, $headers = undef, $response = undef) {
  return if $request->{done};
  $request->{done} = !!1;
  delete $On_cancel{ $request->{guard} } if $request->{guard};

  my ($span, $recorded) = $request->@{qw(span recorded)};
  my $status
    = $headers && !_is_internal_error($headers) ? $headers->{Status} : undef;

  $span->set_status(_failure($headers)) if $span && !$status;
  $request->{http}->record_response(
    $span,
    $recorded,
    status    => $status,
    body_size => $status && $headers->{'content-length'},
    for_event => sub {
      return (
        request_headers  => $request->{headers},
        response_headers => _real_headers($headers),
        hint             => {
          request => {
            method  => $request->{method},
            url     => $request->{url},
            headers => $request->{headers},
          },
          response => $response,
        },
      );
    },
  );
  $span->end if $span;
  return;
}

# AnyEvent::HTTP's pseudo-headers (Status, Reason, URL...) are capitalized,
# the names of the response's headers in lower case
sub _real_headers ($headers) {
  return { map { ($_ => $headers->{$_}) } grep {/\A[a-z]/} keys $headers->%* };
}

# The span status of a request without response: one the application
# cancelled did not fail
sub _failure ($headers) {
  return Sentry::Internal::SpanStatus->from_failed($headers
      && $headers->{Status} != CLIENT_CANCELLED);
}

# AnyEvent::HTTP's own statuses come without a response (no HTTPVersion),
# or replace that of an incomplete one (OrigStatus); a server may answer
# with 59x itself
sub _is_internal_error ($headers) {
  return ($headers->{Status} // '') =~ CLIENT_STATUS
    && (!defined $headers->{HTTPVersion} || defined $headers->{OrigStatus});
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::AnyEventHTTP - Spans and breadcrumbs for AnyEvent::HTTP

=head1 DESCRIPTION

Enabled by default. Records every request the application sends with
L<AnyEvent::HTTP> (C<http_request>, C<http_get>, C<http_post>,
C<http_head>) as span (op C<http.client>) and breadcrumb (category
C<http>), like L<Sentry::Integration::HttpTiny>. The span starts with the call and ends
when the response arrives, before the application's callback runs; that
callback runs in the scopes of the call (see L<Sentry::SDK/"SCOPES">), so
requests made in it are children of the same span. What it records, also
of the URL, see L<Sentry::SDK/"Outgoing HTTP requests">.

A request whose redirects AnyEvent::HTTP follows is one span, with the
status of the last response. A request that fails without a complete
response (AnyEvent::HTTP's statuses 595 to 597 and 599: connection, TLS,
body, a garbled URL) gets the span status C<error> and no status
code. A request the application cancels did not fail and keeps the span
status C<ok>: by dropping the guard C<http_request> returned, or by
returning false from C<on_header> or C<on_body> (status 598).

Adds the C<sentry-trace> and C<baggage> headers (see
L<Sentry::SDK/"trace_propagation_targets">) to each request of a redirect
chain whose URL matches, keeping C<baggage> entries of other vendors. The
headers are added to a copy: the application's hash keeps its headers.

Failed requests (5xx) become events, see
L<Sentry::SDK/"capture_failed_requests">.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">. The application's copies of
C<http_request> imported before L<Sentry::SDK/"init"> are wrapped, too.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">: relies on
C<guard> of L<AnyEvent::Util>.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.anyevent_http>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
