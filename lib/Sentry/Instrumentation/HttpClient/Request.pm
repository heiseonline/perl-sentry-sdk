package Sentry::Instrumentation::HttpClient::Request;
use Sentry::Internal::Base -base;

has method    => sub { die 'method is required' };
has url       => sub { die 'url is required' };
has query     => undef;
has operation => undef;
has data      => sub { {} };

# https://develop.sentry.dev/sdk/telemetry/traces/structuring-data/: named
# METHOD scheme://host/path, followed by the operation of
# with_request_details in parentheses
# Spec: foundations/client/integrations/http-client/#performance-spans,
# foundations/client/integrations/graphql/#graphql-performance--client
sub span_context ($self) {
  my $operation = $self->operation;
  return {
    op          => 'http.client',
    description => join(' ',
      $self->method, $self->url, defined $operation ? "($operation)" : ()),
    data => { 'url.full' => $self->url, $self->_common_data },
  };
}

# https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/breadcrumbs/:
# the data of http breadcrumbs has the url
sub breadcrumb_data ($self) {
  return { url => $self->url, $self->_common_data };
}

sub _common_data ($self) {
  my $query = $self->query;
  return (
    'http.request.method' => $self->method,
    defined $query && length $query ? ('http.query' => $query) : (),
    $self->data->%*,
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::HttpClient::Request - An outgoing HTTP request as recorded

=head1 DESCRIPTION

Made by
L<Sentry::Instrumentation::HttpClient/"request">, already scrubbed.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 ATTRIBUTES

=head2 method

The HTTP method.

=head2 url

Without user info, query and fragment.

=head2 query

The query, its sensitive parameters filtered; undef if none.

=head2 operation

What the request is about, named in parentheses after the URL (e.g. the
GraphQL operation).

=head2 data

Further attributes of the span and data of the breadcrumb.

=head1 METHODS

=head2 span_context

The context of the request's span, for
L<Sentry::Instrumentation/"in_span">: op C<http.client>, named after method
and URL, with the attributes C<url.full>, C<http.request.method> and
C<http.query>.

=head2 breadcrumb_data

The data of the request's breadcrumb: C<url>, C<http.request.method> and
C<http.query>.

=cut
