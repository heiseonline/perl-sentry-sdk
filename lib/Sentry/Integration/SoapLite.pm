package Sentry::Integration::SoapLite;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Scalar::Util                 qw(blessed);
use Sentry::Internal::SpanStatus ();

# Its wrappers sit between the application and SOAP::Lite: croak (e.g. of
# the default on_fault) reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.rpc.soap_lite'}

sub install ($self) {

  # Every call of a remote method, also those dispatched by AUTOLOAD
  # ($soap->getQuote) and autodispatch. call assigns the values of output
  # parameters to its arguments, the caller's variables: they go as given.
  $self->patch(
    'SOAP::Lite',
    'SOAP::Lite',
    'call',
    {
      before => sub ($integration, $context, $soap, $method = undef, @) {
        my $instrumentation = $integration->instrumentation($context);
        my $parent          = $instrumentation->parent_span or return;

        # The request of the transport (e.g. LWP::UserAgent's) is a child
        return {
          soap            => $soap,
          instrumentation => $instrumentation,
          span            => $instrumentation->start_active_child_span(
            $parent, _span_context($instrumentation, $soap, $method)
          ),
        };
      },
      after => sub ($integration, $context, $state, $outcome) {
        my $span = $state->{span};
        $span->set_status(Sentry::Internal::SpanStatus::ERROR)
          if $span
          && $outcome->has_returned
          && _failed($state->{soap}, $outcome->value);
      },
      finally => sub ($integration, $context, $state, $outcome) {
        $state->{instrumentation}->end_span($state->{span}, $outcome);
      },
    }
  );

  return;
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['SOAP::Lite', qw(endpoint proxy transport)]);
}

sub _span_context ($instrumentation, $soap, $method) {
  my $name
    = blessed $method && $method->isa('SOAP::Data') ? $method->name : $method;

  # The endpoint of the call, if set, else the one of the proxy (client)
  my $client   = $soap->proxy;
  my $endpoint = $soap->endpoint // (blessed $client
      && $client->can('endpoint') ? $client->endpoint : undef);
  my $scrubber = $instrumentation->scrubber;
  return {
    op          => 'rpc',
    description => $name,
    data        => {
      'rpc.system.name' => 'soap',
      defined $name ? ('rpc.method' => $name) : (),
      defined $endpoint
      ? ('url.full' => $scrubber->outgoing_url($endpoint)->to_string)
      : (),
    },
  };
}

# A fault the server answered with, or a failed transport (its fault
# handler may return anything)
sub _failed ($soap, $result) {
  return !!1 if blessed $result && $result->isa('SOAP::SOM') && $result->fault;
  my $transport = $soap->transport;
  return !!($transport && !$transport->is_success);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::SoapLite - Spans for SOAP::Lite calls

=head1 DESCRIPTION

Enabled by default. Records every call of a remote method with
L<SOAP::Lite> (C<< $soap->call('getQuote', ...) >>, C<< $soap->getQuote(...) >>
and autodispatched calls) as span with op C<rpc>, named after the method,
with the attributes C<rpc.system.name> (C<soap>), C<rpc.method> and C<url.full>, the
endpoint recorded like the URLs of HTTP clients (see
L<Sentry::SDK/"Outgoing HTTP requests">).
Neither parameters nor results are recorded.

The HTTP request of the call is a child span (op C<http.client>, by
L<Sentry::Integration::LwpUserAgent>), which also passes the trace on and
records the breadcrumb: the call itself gets none. A fault, of the server
or of the transport, gives the span the status C<error>; what the
call returns or throws is unchanged.

Calls are only recorded within a span, e.g. of a request.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">; C<breadcrumbs> has no
effect.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.rpc.soap_lite> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
