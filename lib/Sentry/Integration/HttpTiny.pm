package Sentry::Integration::HttpTiny;
use Sentry::Internal::Base 'Sentry::Integration::Base';

# Its wrappers sit between the application and HTTP::Tiny: croak reports
# the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

use Sentry::Instrumentation::Local qw(local_elements);
use Sentry::Internal::HttpTiny     qw(is_internal_error);
use Sentry::Internal::SpanStatus   ();

sub origin ($self) {'auto.http.http_tiny'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

# The request() being recorded: its span, the headers the application
# passed, which each request of its redirect chain starts from, and the
# instrumentation of its call
our $Request;    ## no critic (Variables::ProhibitPackageVars)

sub install ($self) {

  # Every method sending a request (get, post, mirror, post_form, ...) calls
  # request(), which follows redirects itself: one span, as the application
  # sees it. It returns one response in any context: called for it in void
  # context, too, the SDK gets it.
  $self->patch(
    'HTTP::Tiny',
    'HTTP::Tiny',
    'request',
    {
      before         => \&_start_request,
      arguments      => \&_with_copied_options,
      after          => \&_record_request,
      finally        => \&_end_request,
      scalar_in_void => 1,
    }
  );

  # Each request of the redirect chain, to which the trace headers go only
  # if its URL matches trace_propagation_targets
  $self->patch('HTTP::Tiny', 'HTTP::Tiny', '_request',
    { before => \&_with_trace_headers });

  return;
}

# Wrong arguments croak in HTTP::Tiny, as without the SDK
sub _start_request ($integration, $context, $http, @args) {
  my ($method, $url, @options) = @args;
  my $options = $options[0];

  my $http_client = $integration->instrumentation($context);
  my $headers     = ref $options eq 'HASH' ? $options->{headers} : undef;
  return
    if $http_client->is_to_sentry($url,
      ref $headers eq 'HASH' ? $headers : undef);
  return if !(@options ? @options == 1 && ref $options eq 'HASH' : @args == 2);
  my $request = $http_client->request($method, $url) or return;

  # HTTP::Tiny keeps state in the options, and the trace headers go into
  # them: a copy, the application's hash stays as it is
  my $copy  = { ($options // {})->%* };
  my $span  = $http_client->start_span(sub { $request->span_context });
  my $state = {
    tiny    => $http,
    http    => $http_client,
    request => $request,
    span    => $span,
    options => $options,
    copy    => $copy,
    headers => $copy->{headers},
    method  => $method,
    url     => $url,
    outer   => $Request,
  };

  # Until finally, which runs however the call ends
  return $Request = $state;
}

sub _with_copied_options ($integration, $context, $state, $http, @) {
  return ($http, $state->{method}, $state->{url}, $state->{copy});
}

sub _record_request ($integration, $context, $state, $outcome) {
  _record(
    $state->{http},
    $state->{span},
    $state->{request},
    $outcome->value,
    sub { {
      method  => $state->{method},
      url     => $state->{url},
      headers => _headers($state->{tiny}, $state->{options}),
    } }
  );
  return;
}

sub _end_request ($integration, $context, $state, $outcome) {
  $Request = $state->{outer};
  $state->{http}->end_span($state->{span}, $outcome);
  return;
}

sub _with_trace_headers ($integration, $context, $http, $method, $url,
  $options = undef, @) {
  return if !$Request || ref $options ne 'HASH';
  return local_elements($options, headers => _trace_headers($http, $url));
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['HTTP::Tiny', qw(_request default_headers)]);
}

# The headers of the request() with the trace headers for $url. Names are
# case-insensitive: those of the options replace the default headers.
sub _trace_headers ($http, $url) {
  my %headers = ($Request->{headers} // {})->%*;
  $Request->{http}->propagate_trace(
    $Request->{span},
    $url,
    sub ($name, @value) {
      my @given = grep { lc eq $name } keys %headers;
      if (!@value) {
        return _joined($headers{ $given[0] }) if @given;
        my $defaults = $http->default_headers // {};
        my ($default) = grep { lc eq $name } keys $defaults->%*;
        return defined $default ? _joined($defaults->{$default}) : undef;
      }
      delete @headers{@given};
      $headers{$name} = $value[0];
    }
  );
  return \%headers;
}

# Repeated headers may be given as array ref
sub _joined ($value) {
  return ref $value eq 'ARRAY' ? join(',', $value->@*) : $value;
}

# $hint_request returns the request as the hint of the error of a failed
# one has it
sub _record ($http, $span, $request, $response, $hint_request) {
  my $status = ref $response eq 'HASH'
    && !is_internal_error($response) ? $response->{status} : undef;

  $span->set_status(Sentry::Internal::SpanStatus::ERROR) if $span && !$status;
  $http->record_response(
    $span, $request,
    status    => $status,
    body_size => $status && $response->{headers}{'content-length'},
    for_event => sub {
      my $hint = { request => $hint_request->(), response => $response };
      return (
        request_headers  => $hint->{request}{headers},
        response_headers => $response->{headers},
        hint             => $hint,
      );
    },
  );
  return;
}

# The headers the application sent: the default headers, those of the
# options replacing them case-insensitively
sub _headers ($http, $options) {
  my %headers  = (($options // {})->{headers} // {})->%*;
  my %given    = map { (lc $_ => 1) } keys %headers;
  my $defaults = $http->default_headers // {};
  $headers{$_} = $defaults->{$_}
    for grep { !$given{ lc $_ } } keys $defaults->%*;
  return \%headers;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::HttpTiny - Spans and breadcrumbs for HTTP::Tiny

=head1 DESCRIPTION

Enabled by default. Records every request the application sends with
L<HTTP::Tiny> (C<get>, C<post>, C<request>, C<mirror>, C<post_form>, ...)
as span (op C<http.client>) and breadcrumb (category C<http>), like
L<Sentry::Integration::LwpUserAgent>. A request whose redirects HTTP::Tiny
follows is one span, with the status of the last response. A request that
fails without response (HTTP::Tiny's status 599: connection, TLS, timeout)
gets the span status C<error> and no status code. What it records, also
of the URL, see L<Sentry::SDK/"Outgoing HTTP requests">.

Adds the C<sentry-trace> and C<baggage> headers (see
L<Sentry::SDK/"trace_propagation_targets">) to each request of a redirect
chain whose URL matches, keeping C<baggage> entries of other vendors, also
those of C<default_headers>. The headers are added to a copy of the
options: the application's hash keeps its headers (nor does it get the
state HTTP::Tiny keeps in the options of a redirect chain).

The SDK's own requests to Sentry are not recorded. Failed requests (5xx)
become events, see L<Sentry::SDK/"capture_failed_requests">.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">: relies on HTTP::Tiny's
C<_request>, which sends each request of a redirect chain.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.http_tiny> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
