package Sentry::Integration::GraphQLClient;
use Sentry::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash     qw(fieldhash);
use Scalar::Util              qw(blessed reftype);
use Sentry::DataScrubber      ();
use Sentry::GraphQL::Document ();
use Sentry::Scope             ();

# Its wrapper sits between the application and GraphQL::Client: croak
# reports the application's line, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

sub setup_once ($self, $add_global_event_processor) {
  $self->SUPER::setup_once($add_global_event_processor);
  $add_global_event_processor->(\&_add_failed_request);
  return;
}

# Like sentry-python's gql integration: the operation goes to the span of
# the HTTP request, a request that failed to the events of the unit of work
sub install ($self) {
  $self->patch(
    'GraphQL::Client',
    'GraphQL::Client',
    'execute',
    sub ($integration, $orig, $client, @args) {
      my $request
        = Sentry::Integration::Base::guarded(
          sub { $integration->_request($client, @args) })
        or return $orig->($client, @args);

      # No span of its own: the HTTP client integration records the request.
      # Called in void context, it returns the errors all the same: execute
      # returns a scalar in any context.
      return scalar $integration->in_child_span(
        undef,
        {},
        sub ($) {
          return $integration->with_http_request_details($request->{http},
            sub { $orig->($client, @args) });
        },
        sub ($span, $error, $result = undef) {
          $integration->_record($client, $request, $error, $result);
        }
      );
    }
  );
  return;
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['GraphQL::Client', qw(url unpack transport)]);
}

# The arguments of execute: the options may take the place of the
# operation name
sub _request (
  $self, $client,
  $query          = undef,
  $variables      = undef,
  $operation_name = undef,
  $options        = undef
) {
  ($operation_name, $options) = (undef, $operation_name)
    if (reftype($operation_name) // '') eq 'HASH';
  $options = {} if (reftype($options) // '') ne 'HASH';

  # GraphQL::Client sends none then
  $operation_name = undef if !$operation_name;

  my $pii       = Sentry::Scope->get_client->get_options->{send_default_pii};
  my $operation = Sentry::GraphQL::Document->operation($query, $operation_name);
  my $label     = join ' ', grep {defined} $operation->@{qw(type name)};
  return {
    query     => $query,
    variables => $variables,
    operation => $operation,

    # The transport takes them out of the options
    url    => $options->{url},
    method => $options->{method},

    http => {
      length $label ? (operation => $label) : (),
      data => {
        defined $operation->{name}
        ? ('graphql.operation.name' => $operation->{name})
        : (),
        defined $operation->{type}
        ? ('graphql.operation.type' => $operation->{type})
        : (),
        $pii && defined $query ? ('graphql.document' => $query) : (),
      },

      # Requests sent with GET carry the document and the variables in the
      # query string
      sensitive_query_parameters => $pii ? [] : [qw(query variables)],
    },
  };
}

# GraphQL::Client dies with the errors (unpack), returns them, or does
# either with a Future
sub _record ($self, $client, $request, $error, $result) {
  if (defined $error) {
    $self->_failed($client, $request, $error->{response})
      if _is_client_error($error);
  } elsif (blessed $result && $result->isa('Future')) {
    my $in_scopes = Sentry::Scope->bind_scopes(sub ($code) {
      $code->();
    });
    $result->on_ready(sub ($future) {
      Sentry::Integration::Base::guarded(sub {
        $in_scopes->(
          sub { $self->_record_future($client, $request, $future) });
      });
    });
  } else {
    $self->_record_response($client, $request, $result);
  }
  return;
}

sub _record_future ($self, $client, $request, $future) {
  if ($future->is_failed) {
    my (undef, $category, $response) = $future->failure;
    $self->_failed($client, $request, $response)
      if ($category // '') eq 'graphql';
  } elsif ($future->is_done) {
    $self->_record_response($client, $request, scalar $future->result);
  }
  return;
}

# The last GraphQL request of the unit of work (e.g. the request served)
# that failed, by isolation scope: what the events of the unit of work
# get, as sentry-python's gql integration adds it to the event of the
# error it raises. GraphQL::Client leaves raising to the application, if
# unpack is off. Gone with the isolation scope; a later request that
# succeeds ends it, too.
fieldhash my %Failed;

# Unpacked, the result is the data, which may have a field named errors
sub _record_response ($self, $client, $request, $response) {
  if ( !$client->unpack
    && ref $response eq 'HASH'
    && ref $response->{errors} eq 'ARRAY'
    && $response->{errors}->@*) {
    $self->_failed($client, $request, $response);
  } else {
    delete $Failed{ Sentry::Scope->get_isolation_scope };
  }
  return;
}

sub _is_client_error ($error) {
  return
       blessed $error
    && $error->isa('GraphQL::Client::Error')
    && ($error->{type} // '') eq 'graphql';
}

# Error messages of GraphQL servers may name what the request was about,
# e.g. "No user with email ...": only with send_default_pii, like the
# errors sentry-python adds to events
sub _failed ($self, $client, $request, $response) {
  my $errors    = ref $response eq 'HASH' ? $response->{errors} : undef;
  my $scrubber  = Sentry::DataScrubber->from_current_client;
  my $pii       = $scrubber->send_default_pii;
  my $operation = $request->{operation};

  $self->add_breadcrumb({
    type     => 'error',
    category => 'graphql',
    level    => 'error',
    message  => 'GraphQL errors',
    data     => {
      defined $operation->{name}
      ? ('graphql.operation.name' => $operation->{name})
      : (),
      defined $operation->{type}
      ? ('graphql.operation.type' => $operation->{type})
      : (),
      $pii && ref $errors eq 'ARRAY'
      ? ('graphql.errors' =>
          [map { ref $_ eq 'HASH' ? $_->{message} : undef } $errors->@*])
      : (),
    },
  })
    if $self->breadcrumbs;

  $Failed{ Sentry::Scope->get_isolation_scope } = {
    request  => _graphql_request($scrubber, $client, $request),
    response => $pii && { type => 'response', data => { errors => $errors } },
  };
  return;
}

# Like sentry-python: the event's request becomes the GraphQL request,
# keeping the parts it does not set (e.g. the headers of the request
# served). The document and the variables only with send_default_pii, as
# in sentry-python 2.x (3.x sends the document by default, see its option
# data_collection).
sub _graphql_request ($scrubber, $client, $request) {
  my $transport = $client->transport;
  my $full_url  = $request->{url}
    || ($transport->can('url') ? $transport->url : $client->url);
  my ($url, $query_string)
    = defined $full_url ? $scrubber->url_and_query($full_url) : ();
  my $data = $scrubber->send_default_pii && $scrubber->body({
    defined $request->{query} ? (query => $request->{query}) : (),
    defined $request->{operation}{name}
    ? (operationName => $request->{operation}{name})
    : (),
    ref $request->{variables} eq 'HASH'
      && $request->{variables}->%* ? (variables => $request->{variables}) : (),
  });

  # Transports without a method send with POST
  return {
    api_target => 'graphql',
    method     => uc(
      $request->{method}
        // ($transport->can('method') ? $transport->method : 'POST')
    ),
    defined $url ? (url => $url) : (),
    defined $query_string
      && length $query_string ? (query_string => $query_string) : (),
    $data ? (data => $data) : (),
  };
}

# Errors and messages, not transactions or feedback
sub _add_failed_request ($event, $hint) {
  return $event if defined $event->{type};
  my $failed = $Failed{ Sentry::Scope->get_isolation_scope } or return $event;
  return $event if !Sentry::Scope->get_client->get_integration(__PACKAGE__);

  $event->{request} = { ($event->{request} // {})->%*, $failed->{request}->%* };
  $event->{contexts}
    = { ($event->{contexts} // {})->%*, response => $failed->{response} }
    if $failed->{response};
  return $event;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::GraphQLClient - Operations and failed requests of GraphQL::Client

=head1 DESCRIPTION

Enabled by default. For requests of L<GraphQL::Client>'s C<execute>, like
sentry-python's gql integration and the JavaScript SDK's GraphQL client
integration:

=over

=item *

The span (op C<http.client>) and breadcrumb of the HTTP request, recorded by
the integration of the HTTP client GraphQL::Client uses (L<HTTP::Tiny> by
default, L<Mojo::UserAgent>, L<LWP::UserAgent>, L<AnyEvent::HTTP>), get the
operation: C<graphql.operation.type> and C<graphql.operation.name> as data,
and in parentheses after the URL in the description, e.g. C<POST
https://api.example.com/graphql (query GetUser)>. The name is the operation
name passed to C<execute>, else that of the only operation of the query
document, whose type is taken from the document. Of a document with several
operations and no operation name, neither is known. With
L<Sentry::SDK/"send_default_pii">, the document is added as
C<graphql.document>; otherwise the parameters C<query> and C<variables> of
requests sent with GET are filtered from C<http.query>.

=item *

A request whose response has errors creates no event: GraphQL::Client
returns the errors (or dies with them, with C<unpack>), the application
decides what is an error. The events of the unit of work (e.g. the request
the application serves) captured afterwards get the GraphQL request, as
sentry-python's gql integration adds it to the event of the error it
raises: C<api_target> C<graphql>, method, URL and query string, without
credentials, in the event's C<request> (its other parts, e.g. the headers
of the request served, stay). With L<Sentry::SDK/"send_default_pii">, its
C<data> has the C<query>, the C<operationName> and the C<variables>
(sensitive ones filtered, limited by
L<Sentry::SDK/"max_request_body_size">), and the C<response> context the
errors. So the application's own error after checking the response, or the
C<GraphQL::Client::Error> it lets end the request, is reported once, with
the GraphQL request. Only the last request that failed is kept, until a
later one succeeds or the unit of work ends; transactions and feedback do
not get it.

That includes errors of the transport, which GraphQL::Client reports as
GraphQL errors (e.g. an HTTP status 500). A Future that C<execute> returns
is recorded when it is ready, in the scopes of the call.

A breadcrumb (type C<error>, category C<graphql>) records the failed
request with C<graphql.operation.type> and C<graphql.operation.name>; the
error messages (C<graphql.errors>) only with
L<Sentry::SDK/"send_default_pii">, as they may name what the request was
about.

=back

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 setup_once

See L<Sentry::Integration::Base/"setup_once">. Also adds the event
processor that gives events the GraphQL request that failed.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=cut
