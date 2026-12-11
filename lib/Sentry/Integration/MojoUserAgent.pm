package Sentry::Integration::MojoUserAgent;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Internal::Guard      ();
use Sentry::Instrumentation      qw(guarded);
use Sentry::Scope                ();
use Sentry::Internal::SpanStatus ();

sub origin ($self) {'auto.http.mojo_useragent'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

sub install ($self) {
  $self->patch(
    'Mojo::UserAgent',
    'Mojo::UserAgent',
    'start',
    sub ($integration, $orig, $ua, $tx, $cb = undef) {

      # Requests to Sentry: with its auth header, or to the client's DSN
      return $orig->($ua, $tx, $cb)
        if $tx->req->headers->header('x-sentry-auth')
        || $integration->instrumentation->is_to_sentry($tx->req->url->to_abs);

      my $on_response = guarded(sub { $integration->_start($tx, !!$cb) })
        // sub { };

      # Non-blocking: start() returns right away, the response arrives later.
      # The caller's callback must run even if recording fails, or promises
      # and event loops waiting for it would hang.
      return $orig->(
        $ua, $tx,
        sub ($ua, $tx) {
          guarded(sub { $on_response->($tx) });
          $cb->($ua, $tx);
        }
      ) if $cb;

      # The response has arrived when start() returns, unless it died
      my $result = Sentry::Internal::Guard->call(sub { $orig->($ua, $tx) },
        sub ($failed, $) { $on_response->($tx, $failed) });
      guarded(sub { $on_response->($result) });
      return $result;
    }
  );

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

# Starts the span and returns the code recording the response
sub _start ($self, $tx, $asynchronous) {

  # Callbacks of non-blocking requests may run in other scopes: the
  # breadcrumb goes to those of the request
  my @scopes
    = (Sentry::Scope->get_isolation_scope, Sentry::Scope->get_current_scope);
  my $http    = $self->instrumentation;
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

  return sub ($tx, $died = !!0) {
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
