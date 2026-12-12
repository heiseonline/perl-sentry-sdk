package Sentry::Integration::GraphQLClient;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash                               qw(fieldhash);
use Scalar::Util                                        qw(blessed reftype);
use Sentry::Internal::GraphQL::Document                 ();
use Sentry::Instrumentation                             qw(guarded);
use Sentry::Instrumentation::HttpClient                 ();
use Sentry::Instrumentation::HttpClient::FailedRequests ();
use Sentry::Internal::JSON                              qw(true);
use Sentry::Internal::URL                               ();
use Sentry::Internal::Value                             qw(deep_copy);
use Sentry::Scope                                       ();
use Sentry::Scope::Context                              ();
use Sentry::Severity                                    ();

# Its wrapper sits between the application and GraphQL::Client: croak
# reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.graphql.graphql_client'}

# The operation goes to the span of the HTTP request, whose breadcrumb
# becomes that of the operation; a request that failed to an event of its
# own (capture_failed_requests) and to a context of the events of the unit
# of work
sub install ($self) {

  # No span of its own: the HTTP client integration records the request.
  # Called in void context, it returns the errors all the same: execute
  # returns a scalar in any context.
  $self->patch(
    'GraphQL::Client',
    'GraphQL::Client',
    'execute',
    {
      before => sub ($integration, $context, $client, @args) {
        my $request
          = _request($integration->instrumentation($context), $client, @args)
          or return;
        return {
          client  => $client,
          request => $request,
          details =>
            Sentry::Instrumentation::HttpClient->local_request_details(
              $request->{http}
            ),
        };
      },
      after => sub ($integration, $context, $state, $outcome) {
        _record(
          $state->{client}, $state->{request},
          $outcome->error,  $outcome->value
        );
      },
      scalar_in_void => 1,
    }
  );
  return;
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['GraphQL::Client', qw(url unpack transport)]);
}

# The arguments of execute: the options may take the place of the
# operation name. A Future's result arrives later: the request keeps the
# instrumentation of its call.
sub _request (
  $instrumentation, $client,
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

  my $pii = $instrumentation->context->options->send_default_pii;
  my $operation
    = Sentry::Internal::GraphQL::Document->operation($query, $operation_name);
  my $label = join ' ', grep {defined} $operation->@{qw(type name)};

  # What the HTTP client recorded: a reference of its own, as the request
  # held by the callback would hold the callback, a cycle never freed
  my $http_breadcrumb = \my $taken;
  my $request         = {
    instrumentation => $instrumentation,
    http_breadcrumb => $http_breadcrumb,
    query           => $query,
    variables       => $variables,
    operation       => $operation,
    label           => $label,

    # The transport takes them out of the options
    url    => $options->{url},
    method => $options->{method},
  };
  $request->{http} = {
    length $label ? (operation => $label) : (),
    attributes => {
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

# https://develop.sentry.dev/sdk/foundations/client/integrations/graphql/#spec-graphql-breadcrumbs:
# one breadcrumb of the operation, with what the HTTP client recorded
    take_breadcrumb => sub ($breadcrumb) { $$http_breadcrumb = $breadcrumb },

    # Its own event covers it, whatever the status
    records_failure => 0,
  };
  return $request;
}

# GraphQL::Client dies with the errors (unpack), returns them, or does
# either with a Future
sub _record ($client, $request, $error, $result) {
  if (defined $error) {
    _is_client_error($error)
      ? _failed($client, $request, $error->{response})
      : _add_breadcrumb($request);
  } elsif (blessed $result && $result->isa('Future')) {
    my $in_scopes = Sentry::Scope::Context->bind(sub ($code) {
      $code->();
    });
    $result->on_ready(sub ($future) {
      guarded(sub {
        $in_scopes->(sub { _record_future($client, $request, $future) });
      });
    });
  } else {
    _record_response($client, $request, $result);
  }
  return;
}

sub _record_future ($client, $request, $future) {
  if ($future->is_failed) {
    my (undef, $category, $response) = $future->failure;
    ($category // '') eq 'graphql'
      ? _failed($client, $request, $response)
      : _add_breadcrumb($request);
  } elsif ($future->is_done) {
    _record_response($client, $request, scalar $future->result);
  } else {
    _add_breadcrumb($request);    # cancelled
  }
  return;
}

# The context of the last GraphQL request of the unit of work (e.g. the
# request served) that failed, by isolation scope: what the events of the
# unit of work get. GraphQL::Client leaves raising to the application, if
# unpack is off. Gone with the isolation scope; a later request that
# succeeds ends it, too.
fieldhash my %Failed;

# Unpacked, the result is the data, which may have a field named errors
sub _record_response ($client, $request, $response) {
  if ( !$client->unpack
    && ref $response eq 'HASH'
    && ref $response->{errors} eq 'ARRAY'
    && $response->{errors}->@*) {
    _failed($client, $request, $response);
  } else {
    delete $Failed{ Sentry::Scope->get_isolation_scope };
    _add_breadcrumb($request);
  }
  return;
}

sub _is_client_error ($error) {
  return
       blessed $error
    && $error->isa('GraphQL::Client::Error')
    && ($error->{type} // '') eq 'graphql';
}

# https://develop.sentry.dev/sdk/foundations/client/integrations/graphql/#spec-graphql-breadcrumbs:
# type graphql, category the operation type, with the data of the HTTP
# request (its attributes stay on the span: the document must not make
# the event too big). Error messages of GraphQL servers may name what the
# request was about, e.g. "No user with email ...": only with
# send_default_pii.
sub _add_breadcrumb ($request, $errors = undef) {
  my $instrumentation = $request->{instrumentation};
  my $http            = ${ $request->{http_breadcrumb} } // {};
  my $operation       = $request->{operation};
  my $level           = $errors ? Sentry::Severity::ERROR : $http->{level};
  my $pii             = $instrumentation->context->options->send_default_pii;
  $instrumentation->add_breadcrumb({
    type     => 'graphql',
    category => $operation->{type} // 'graphql.operation',
    defined $level ? (level => $level) : (),
    data => {
      ($http->{data} // {})->%*,
      defined $operation->{name}
      ? (operation_name => $operation->{name})
      : (),
      defined $operation->{type} ? (operation_type => $operation->{type})
      : (),
      $pii && ref $errors eq 'ARRAY'
      ? ('graphql.errors' =>
          [map { ref $_ eq 'HASH' ? $_->{message} : undef } $errors->@*])
      : (),
    },
  });
  return;
}

sub _failed ($client, $request, $response) {
  my $errors = ref $response eq 'HASH' ? $response->{errors} : undef;
  _add_breadcrumb($request, $errors // []);

  my $scrubber  = $request->{instrumentation}->scrubber;
  my $graphql   = _graphql_request($scrubber, $client, $request);
  my $data      = _response_data($scrubber, $response);
  my $status    = _status($request);
  my $operation = $request->{operation};

  # A copy: event processors changing an event must not change it
  $Failed{ Sentry::Scope->get_isolation_scope } = deep_copy({
    $graphql->%*,
    defined $operation->{name} ? (operation_name => $operation->{name}) : (),
    defined $operation->{type} ? (operation_type => $operation->{type}) : (),
    defined $status            ? (status_code    => 0+ $status)         : (),
    $data                      ? (response       => $data)              : (),
  });
  _capture($client, $request, $response, $graphql, $data);
  return;
}

sub _status ($request) {
  return (${ $request->{http_breadcrumb} } // {})
    ->{data}{'http.response.status_code'};
}

# Recorded by the HTTP client without status: a timeout, a refused
# connection. Unknown without an HTTP client integration.
sub _got_no_response ($request) {
  my $http = ${ $request->{http_breadcrumb} } or return !!0;
  return !defined $http->{data}{'http.response.status_code'};
}

# Only with send_default_pii, scrubbed and limited like the variables: the
# data may name anyone the request was about
sub _response_data ($scrubber, $response) {
  return undef if !$scrubber->send_default_pii || ref $response ne 'HASH';
  return $scrubber->body($response);
}

# https://develop.sentry.dev/sdk/foundations/client/integrations/graphql/#spec-graphql-client-errors:
# like a failed HTTP request, whatever its status. The hint has the
# response as GraphQL::Client returned it, unscrubbed, as the HTTP client
# integrations give theirs.
sub _capture ($client, $request, $response, $graphql, $data) {
  my $url             = _full_url($client, $request) // return;
  my $instrumentation = $request->{instrumentation};
  my $context         = $instrumentation->context;
  return
    if !Sentry::Instrumentation::HttpClient::FailedRequests->of_options(
      $context->options)->captures_url($url);

  my $status = _status($request);
  my ($message, $fingerprint, $failure)
    = _failure($request, Sentry::Internal::URL->parse("$url"));
  Sentry::Instrumentation::HttpClient::FailedRequests->capture_once(
    $context, $failure,
    sub {
      my $stacktrace = $context->core->current_stacktrace;
      $stacktrace->snapshot(!!1);
      Sentry::Scope->get_current_scope->capture_event_by(
        $context->client,
        {
          level     => Sentry::Severity::ERROR,
          exception => {
            values => [{
              type      => 'GraphQLClientError',
              value     => $message,
              mechanism =>
                { type => $instrumentation->origin, handled => true },
              stacktrace => $stacktrace,
            }]
          },
          request  => { api_target => 'graphql', $graphql->%* },
          contexts => {
            response => {
              type => 'response',
              defined $status ? (status_code => 0+ $status) : (),
              $data           ? (data        => $data)      : (),
            }
          },
          fingerprint => $fingerprint,
        },
        { response => $response }
      );
    }
  );
  return;
}

# The message, the fingerprint and what a unit of work captures once. An
# outage of the backend (server error, throttling, no response) fails
# every operation alike: by server and status, as failed HTTP requests.
# Other failures (errors of a response with success, a 4xx) are the
# operation's: by operation and status, once per endpoint, as operations
# have names of their own. Errors of a response and a failing transport
# group apart, so titles differ.
sub _failure ($request, $endpoint) {
  my $status = _status($request);
  my ($outcome, $suffix)
    = _got_no_response($request) ? ('no response', ' (no response)')
    : defined $status && $status !~ /\A2/ ? ($status, " (HTTP $status)")
    :                                       ($status, '');

  if (
    _got_no_response($request)
    || defined $status
    && Sentry::Instrumentation::HttpClient::FailedRequests
    ->is_backend_failure(
      $status)
  ) {
    my $server      = $endpoint->origin;
    my $fingerprint = ['GraphQLClientError', $server, "$outcome"];
    return ("GraphQL request failed from $server$suffix",
      $fingerprint, $fingerprint);
  }

  my $label       = $request->{label};
  my $fingerprint = [
    map {"$_"} grep {defined} $request->{operation}->@{qw(name type)},
    $outcome
  ];
  my $path = $endpoint->path;
  return (
    join('',
      'GraphQL request failed',
      length $label ? ": $label" : (), $suffix),
    $fingerprint,
    [
      'GraphQLClientError',
      $endpoint->origin . (defined $path && length $path ? $path : '/'),
      $fingerprint->@*
    ]
  );
}

# The URL the request went to, as the application gave it
sub _full_url ($client, $request) {
  my $transport = $client->transport;
  return $request->{url}
    || ($transport->can('url') ? $transport->url : $client->url);
}

# The GraphQL request, as the GraphQLClientError event and the context
# have it. The document and the variables only with send_default_pii.
sub _graphql_request ($scrubber, $client, $request) {
  my $full_url = _full_url($client, $request);
  my $url      = defined $full_url ? $scrubber->outgoing_url($full_url) : undef;
  my $query    = $url                        && $url->query;
  my $data     = $scrubber->send_default_pii && $scrubber->body({
    defined $request->{query} ? (query => $request->{query}) : (),
    defined $request->{operation}{name}
    ? (operationName => $request->{operation}{name})
    : (),
    ref $request->{variables} eq 'HASH'
      && $request->{variables}->%* ? (variables => $request->{variables}) : (),
  });

  # Transports without a method send with POST
  my $transport = $client->transport;
  return {
    method => uc(
      $request->{method}
        // ($transport->can('method') ? $transport->method : 'POST')
    ),
    $url
    ? (url => $url->clone(query => undef, fragment => undef)->to_string)
    : (),
    defined $query && length $query ? (query_string => $query) : (),
    $data                           ? (data         => $data)  : (),
  };
}

# The event of a failed HTTP or GraphQL request is about that request
sub _is_of_failed_request ($event) {
  my $values = ref $event->{exception} eq 'HASH' && $event->{exception}{values};
  return
       ref $values eq 'ARRAY'
    && @$values
    && ref $values->[-1] eq 'HASH'
    && ($values->[-1]{type} // '') =~ /\A(?:HTTP|GraphQL)ClientError\z/;
}

# Errors and messages, not feedback, nor events of failed requests. A
# context, not the event's request: that is the request served (the HTTP
# client spec gives the outgoing one only to the event of the failure).
sub process_event ($self, $event, $hint, $client) {
  return $event if defined $event->{type} || _is_of_failed_request($event);
  my $failed = $Failed{ Sentry::Scope->get_isolation_scope } or return $event;

  # Of its own: event processors may change it
  $event->{contexts}{graphql_request} //= deep_copy($failed);
  return $event;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::GraphQLClient - Operations and failed requests of GraphQL::Client

=head1 DESCRIPTION

Enabled by default. For requests of L<GraphQL::Client>'s C<execute>, as
the L<GraphQL spec|https://develop.sentry.dev/sdk/foundations/client/integrations/graphql/>
says:

=over

=item *

The span (op C<http.client>) of the HTTP request, recorded by
the integration of the HTTP client GraphQL::Client uses (L<HTTP::Tiny> by
default, L<Mojo::UserAgent>, L<LWP::UserAgent>, L<AnyEvent::HTTP>), gets the
operation: C<graphql.operation.type> and C<graphql.operation.name> as
attributes, and in parentheses after the URL in the span's name, e.g. C<POST
https://api.example.com/graphql (query GetUser)>. The name is the operation
name passed to C<execute>, else that of the only operation of the query
document, whose type is taken from the document. Of a document with several
operations and no operation name, neither is known. With
L<Sentry::SDK/"send_default_pii">, the document is added as
C<graphql.document>; otherwise the parameters C<query> and C<variables> of
requests sent with GET are filtered from C<url.full> and C<http.query>.

=item *

One breadcrumb of the operation (type C<graphql>, category the operation
type, else C<graphql.operation>), with C<operation_name> and
C<operation_type> and what the HTTP client integration records of the
request (C<url>, C<http.request.method>, C<http.response.status_code>
...), in place of that one's breadcrumb. Its level is C<error> if the
response has errors; their messages (C<graphql.errors>) only with
L<Sentry::SDK/"send_default_pii">, as they may name what the request was
about. The document is never added to it.

=item *

The events of the unit of work (e.g. the request the application serves)
captured after a request whose response has errors get the GraphQL
request as the context C<graphql_request>: C<method>, C<url> and
C<query_string>, recorded like the URLs of HTTP clients (the values of
the query only with L<Sentry::SDK/"send_default_pii">), C<operation_name>,
C<operation_type> and C<status_code>, as far as known. With
L<Sentry::SDK/"send_default_pii">, its C<data> has the C<query>, the
C<operationName> and the C<variables> (sensitive ones filtered, limited
by L<Sentry::SDK/"max_request_body_size">), and its C<response> the
GraphQL response, filtered and limited the same way (left out if too
big). So the application's own error after checking the response, or
the C<GraphQL::Client::Error> it lets end the request, is reported with
it. The event's C<request> stays the request served: the GraphQL
request is only the C<request> of its own event (below), as the HTTP
client integrations do with C<HTTPClientError>. A C<graphql_request>
context the application set wins. Only the last request that failed is
kept, until a later one succeeds or the unit of work ends; spans and
feedback do not get it.

=item *

Such a request is also an error event of its own (unless
L<Sentry::SDK/"capture_failed_requests"> is off), whatever its HTTP status, if its URL matches
L<Sentry::SDK/"failed_request_targets">: the exception
C<GraphQLClientError> (C<GraphQL request failed: query GetUser>, with
the HTTP status if it is no success, e.g. C<(HTTP 502)>, or C<(no
response)>), as
C<request> the GraphQL request (C<api_target> C<graphql>, C<method>,
C<url>, C<query_string> and C<data> as above), the C<response> context
with the HTTP status
(and with L<Sentry::SDK/"send_default_pii"> the GraphQL response as
above), and the fingerprint operation name, operation type and HTTP
status, as far as known. An outage of the backend (a 5xx, 429 or no
response) fails every operation alike: like a failed HTTP request (see
L<Sentry::SDK/"capture_failed_requests">) it is titled and grouped by
server and status (C<GraphQL request failed from https://api.example.com
(HTTP 502)>, fingerprint C<GraphQLClientError>, server, status or C<no
response>), one issue per backend outage rather than one per operation.
A unit of work captures a failure once.
L<Sentry::SDK/"before_send"> gets the GraphQL
response in the hint as C<response>, as GraphQL::Client returned it.
The HTTP client integration captures no C<HTTPClientError> of its own
for the request. Errors GraphQL::Client makes of a request without
response (e.g. a refused connection) count, too, with C<no response> in
place of the status. With
C<unpack>, the C<GraphQL::Client::Error> the application lets end its
request is reported as well, as a second event.

=back

That includes errors of the transport, which GraphQL::Client reports as
GraphQL errors (e.g. an HTTP status 500). A Future that C<execute> returns
is recorded when it is ready, in the scopes of the call.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 process_event

Gives errors and messages the GraphQL request that failed as context
C<graphql_request>. See
L<Sentry::Integration::Base/"process_event">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=cut
