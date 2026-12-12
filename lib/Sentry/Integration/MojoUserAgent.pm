package Sentry::Integration::MojoUserAgent;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation      qw(guarded);
use Sentry::Scope                ();
use Sentry::Internal::SpanStatus ();

sub origin ($self) {'auto.http.mojo_useragent'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

sub install ($self) {

  # Blocking, start() returns the transaction (that of the last redirect)
  # once the response arrived: in void context, too, the SDK gets it
  $self->patch(
    'Mojo::UserAgent',
    'Mojo::UserAgent',
    'start',
    {
      before         => \&_start_request,
      arguments      => \&_with_recording_callback,
      after          => \&_record_blocking,
      scalar_in_void => 1,
    }
  );

  return;
}

sub _start_request ($integration, $context, $ua, $tx, $cb = undef, @) {
  my $http = $integration->instrumentation($context);
  return
    if $http->is_to_sentry($tx->req->url->to_abs,
      sub ($name) { $tx->req->headers->header($name) });
  my ($on_response, $span) = _start($http, $tx, !!$cb);
  return { tx => $tx, cb => $cb, on_response => $on_response, span => $span };
}

# Non-blocking: start() returns right away, the response arrives later. The
# caller's callback must run even if recording fails, or promises and
# event loops waiting for it would hang.
sub _with_recording_callback ($integration, $context, $state, @args) {
  my ($on_response, $cb) = $state->@{qw(on_response cb)};
  return @args if !$cb;
  return (
    @args[0, 1],
    sub ($ua, $tx) {
      guarded(sub { $on_response->($tx) });
      $cb->($ua, $tx);
    }
  );
}

# Blocking: the response has arrived when start() returns, unless it died
sub _record_blocking ($integration, $context, $state, $outcome) {

  # Sent without the SDK's callback, which would have ended the span
  if ($state->{cb}) {
    $state->{span}->end if $state->{span} && !$outcome->has_replaced_arguments;
    return;
  }
  if ($outcome->has_returned) { $state->{on_response}->($outcome->value) }
  else { $state->{on_response}->($state->{tx}, $outcome->has_failed) }
  return;
}

# What _start uses of the transaction (of Mojo::Transaction)
use constant _USED_API => (
  ['Mojo::Transaction',       qw(req res error)],
  ['Mojo::Message::Request',  qw(method url headers)],
  ['Mojo::Message::Response', qw(code)],
  ['Mojo::URL',               qw(to_abs to_string)],
  ['Mojo::Headers',           qw(header to_hash)],
);

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(_USED_API);
}

# Starts the span; returns the code recording the response, and the span
sub _start ($http, $tx, $asynchronous) {

  # Callbacks of non-blocking requests may run in other scopes: the
  # breadcrumb goes to those of the request
  my @scopes
    = (Sentry::Scope->get_isolation_scope, Sentry::Scope->get_current_scope);
  my $req     = $tx->req;
  my $request = $http->request($req->method, $req->url->to_string,
    asynchronous => $asynchronous);
  my $parent = $http->parent_span;
  my $span   = $parent
    && $http->start_child_span($parent, sub { $request->span_context });

  $http->propagate_trace(
    $span,
    $req->url->to_abs->to_string,
    sub (@args) { $req->headers->header(@args) }
  );

  my $record = sub ($tx, $died = !!0) {
    my $status = $tx->res->code;
    $span->set_status(Sentry::Internal::SpanStatus::ERROR)
      if $span && ($died || (!$status && $tx->error));
    Sentry::Scope->use_scopes(
      @scopes,
      sub {
        $http->record_response(
          $died ? undef : $span,
          $request,
          status    => $status,
          body_size => $status && $tx->res->headers->content_length,
          for_event => sub {
            return (
              request_headers  => $req->headers->to_hash,
              response_headers => $tx->res->headers->to_hash,
              hint             => { request => $req, response => $tx->res },
            );
          },
        );
      }
    );
    $span->end if $span;
  };
  return ($record, $span);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MojoUserAgent - Spans and breadcrumbs for Mojo::UserAgent

=head1 DESCRIPTION

Enabled by default. Records blocking and non-blocking requests of
L<Mojo::UserAgent> as span (op C<http.client>) and breadcrumb (category
C<http>), see L<Sentry::SDK/"Outgoing HTTP requests">. Non-blocking
requests are recorded when the response arrives, their breadcrumb goes to
the isolation scope that was in effect when the request was started. A
request to the application's own server (a relative URL) has no
C<server.address> and C<server.port>. Adds the C<sentry-trace> and
C<baggage> headers, see L<Sentry::SDK/"trace_propagation_targets">.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.mojo_useragent> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
