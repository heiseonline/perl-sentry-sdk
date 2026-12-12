package Sentry::Integration::HttpTiny;
use Sentry::Internal::Base 'Sentry::Integration::Base';

# Its wrappers sit between the application and HTTP::Tiny: croak reports
# the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

use Sentry::Instrumentation      ();
use Sentry::Internal::HttpStatus qw(CLIENT_FAILED);
use Sentry::Internal::SpanStatus ();

sub origin ($self) {'auto.http.http_tiny'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::HttpClient'}

# HTTP::Tiny's response to a request that failed without one (connection,
# TLS, timeout): the error is its content
use constant _INTERNAL_ERROR_REASON => 'Internal Exception';

# The request() being recorded: its span and the headers the application
# passed, which each request of its redirect chain starts from
our $Request;    ## no critic (Variables::ProhibitPackageVars)

sub install ($self) {

  # Every method sending a request (get, post, mirror, post_form, ...) calls
  # request(), which follows redirects itself: one span, as the application
  # sees it
  $self->patch(
    'HTTP::Tiny',
    'HTTP::Tiny',
    'request',
    sub ($integration, $orig, $http, @args) {
      my ($method, $url, @options) = @args;
      my $options = $options[0];

      # Wrong arguments croak in HTTP::Tiny, as without the SDK
      my $http_client = $integration->instrumentation;
      my $headers     = ref $options eq 'HASH' ? $options->{headers} : undef;
      return $orig->($http, @args)
        if $http_client->is_to_sentry($url,
          ref $headers eq 'HASH' ? $headers : undef);
      my $request
        = (@options ? @options == 1 && ref $options eq 'HASH' : @args == 2)
        && Sentry::Instrumentation::guarded(
          sub { $http_client->request($method, $url) })
        or return $orig->($http, @args);

      # HTTP::Tiny keeps state in the options, and the trace headers go into
      # them: a copy, the application's hash stays as it is
      my $copy = { ($options // {})->%* };

      # request() returns one response in any context: called for it in
      # void context, too, the SDK gets it
      return scalar $http_client->in_span(
        sub { $request->span_context },
        sub ($span) {
          local $Request = { span => $span, headers => $copy->{headers} };    ## no critic (Variables::ProhibitLocalVars)
          return $orig->($http, $method, $url, $copy);
        },
        sub ($span, $error, $response = undef) {
          $integration->_record(
            $span, $request,
            $response,
            sub { {
              method  => $method,
              url     => $url,
              headers => _headers($http, $options),
            } }
          );
        }
      );
    }
  );

  # Each request of the redirect chain, to which the trace headers go only
  # if its URL matches trace_propagation_targets
  $self->patch(
    'HTTP::Tiny',
    'HTTP::Tiny',
    '_request',
    sub ($integration, $orig, @args) {
      my ($http, $method, $url, $options, @rest) = @args;
      return $orig->(@args) if !$Request || ref $options ne 'HASH';

      my $headers
        = Sentry::Instrumentation::guarded(
          sub { $integration->_trace_headers($http, $url) })
        // $options->{headers};
      local $options->{headers} = $headers;    ## no critic (Variables::ProhibitLocalVars)
      return $orig->($http, $method, $url, $options, @rest);
    }
  );

  return;
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['HTTP::Tiny', qw(_request default_headers)]);
}

# The headers of the request() with the trace headers for $url. Names are
# case-insensitive: those of the options replace the default headers.
sub _trace_headers ($self, $http, $url) {
  my %headers = ($Request->{headers} // {})->%*;
  $self->instrumentation->propagate_trace(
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
sub _record ($self, $span, $request, $response, $hint_request) {
  my $status = ref $response eq 'HASH'
    && !_is_internal_error($response) ? $response->{status} : undef;

  $span->set_status(Sentry::Internal::SpanStatus::ERROR) if $span && !$status;
  $self->instrumentation->record_response(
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

sub _is_internal_error ($response) {
  return ($response->{status} // 0) == CLIENT_FAILED
    && ($response->{reason} // '') eq _INTERNAL_ERROR_REASON;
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
