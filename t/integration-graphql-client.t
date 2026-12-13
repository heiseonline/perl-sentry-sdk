use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;

BEGIN {
  eval {
    require GraphQL::Client;
    1;
  } or plan skip_all => 'GraphQL::Client not installed';
}

use HTTP::Tiny;
use Local::HttpServer;
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Mock::Sentry::Transport::HTTP;
use Sentry::Internal::Process ();
use Sentry::Client;
use Sentry::Integration::GraphQLClient;
use Sentry::Integration::HttpTiny;
use Sentry::Internal::JSON qw(encode_json json_true);
use Scalar::Util qw(weaken);
use Sentry::Scope;
use Sentry::Test::Clock;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# For GraphQL::Client with a user agent returning Futures
my $Has_future = eval {
  require Future;
  1;
};

# The proxy of the developer's machine must not get in the way
delete @ENV{qw(
  http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
), qw(no_proxy NO_PROXY)};

my @integrations = (
  Sentry::Integration::GraphQLClient->new,
  Sentry::Integration::HttpTiny->new,
);

use constant QUERY => 'query GetUser($id: ID!, $password: String) { user(id: $id) { name } }';
use constant VARIABLES => { id => 1, password => 'secret' };
use constant ERRORS => [
  { message => 'no such user', path => ['user'], locations => [] },
];

# A server answering $count requests with $body as JSON
sub server($body, $status = '200 OK', $count = 1) {
  my $json = encode_json($body);
  return Local::HttpServer->start(
    ("HTTP/1.1 $status\r\nContent-Type: application/json\r\n" .
      'Content-Length: ' .
      length($json) .
      "\r\nConnection: close\r\n\r\n$json") x
      $count,
  );
}

# A transport handing out the given result, like GraphQL::Client::http
# with a user agent returning Futures
{
  package Local::FutureTransport;
  sub new($class, %args) {
    bless { %args }, $class;
  }
  sub execute($self, $request, $options) {
    $self->{result};
  }
}

describe 'Sentry::Integration::GraphQLClient' => sub {
  my ($transport, $span, $clock);

  my $init = sub (%options) {
    $transport = Mock::Sentry::Transport::HTTP->new;
    fresh_scopes(
      Sentry::Client->new(transport => $transport, options => {
        dsn => 'https://public@o42.ingest.example.com/1',
        traces_sample_rate => 1,
        integrations => [@integrations],

        # The events of the unit of work, without those of its own
        capture_failed_requests => 0,
        %options,
      }),
    );
    $span = start_root_span();
  };

  # The spans sent but the root as [name, attributes]
  my $spans = sub () {
    return [
      map { [$_->{name}, attributes_of($_)] }
        grep { !$_->{is_segment} }
        sent_spans()->@*,
    ];
  };

  # The parts of the events about the GraphQL request
  my $events = sub () {
    return [
      map {
        my $exception = thrown_exception($_);
        +{
          exception => { $exception->%{qw(type value mechanism)} },
          request => $_->{request},
          response => $_->{contexts}{response},
          graphql => $_->{contexts}{graphql_request},
        };
      } $transport->events_sent->@*,
    ];
  };

  # A program just started, with the integrations installed
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $_->setup_once for @integrations;
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    $init->();
  };

  after each => sub {
    fresh_scopes();
    $clock->unfreeze;
  };

  # The breadcrumb of a GraphQL request: its HTTP request's, merged
  my $graphql_breadcrumb = sub ($url, $level, %data) {
    return {
      timestamp => EPOCH,
      type => 'graphql',
      category => $data{operation_type} // 'graphql.operation',
      level => $level,
      data => {
        url => $url,
        'http.request.method' => 'POST',
        'http.response.status_code' => 200,
        %data,
      },
    };
  };

  it 'adds the operation of the document to the span of the request' => sub {
    my $server = server({ data => { user => { name => 'Ada' } } });
    my $url = $server->url('/graphql');
    my $response = GraphQL::Client->new(url => $url)->execute(
      QUERY,
      VARIABLES,
      { headers => { 'X-Test' => 1 } },
    );
    my ($request) = $server->requests->@*;

    my $size = length encode_json({ data => { user => { name => 'Ada' } } });
    is_deeply
      [
        $response,
        $spans->(),
        Sentry::Scope->get_isolation_scope->breadcrumbs,
        $request =~ /^X-Test: 1\r$/m ? 'headers passed' : $request,
        $transport->events_sent,
      ],
      [
        { data => { user => { name => 'Ada' } } },
        [
          [
            "POST $url (query GetUser)",
            {
              'url.full' => $url,
              'server.address' => '127.0.0.1',
              'server.port' => $server->port,
              'http.request.method' => 'POST',
              'http.response.status_code' => 200,
              'sentry.status_code' => '200',
              'http.response.body.size' => $size,
              'graphql.operation.name' => 'GetUser',
              'graphql.operation.type' => 'query',
            },
          ],
        ],
        [
          $graphql_breadcrumb->(
            $url,
            'info',
            'http.response.body.size' => $size,
            operation_name => 'GetUser',
            operation_type => 'query',
          ),
        ],
        'headers passed',
        [],
      ];
  };

  # The data of the span of a request answered with { data => {} }
  my $span_data = sub ($url, %data) {
    my ($port) = $url =~ /:([0-9]+)/;
    return {
      'url.full' => $url,
      'server.address' => '127.0.0.1',
      'server.port' => 0 + $port,
      'http.request.method' => 'POST',
      'http.response.status_code' => 200,
      'sentry.status_code' => '200',
      'http.response.body.size' => length encode_json({ data => {} }),
      %data,
    };
  };

  it 'takes the operation named in the call' => sub {
    my $server = server({ data => {} }, '200 OK', 4);
    my $url = $server->url('/graphql');
    my $client = GraphQL::Client->new(url => $url);

    my $document = 'query A { a } mutation B { b }';
    $client->execute($document, undef, 'B');
    $client->execute($document);
    $client->execute('{ a }', {}, 'Unknown');
    $client->execute('{ a }', {}, '');

    is_deeply $spans->(), [
      [
        "POST $url (mutation B)",
        $span_data->(
          $url,
          'graphql.operation.name' => 'B',
          'graphql.operation.type' => 'mutation',
        ),
      ],
      ["POST $url", $span_data->($url)],
      [
        "POST $url (Unknown)",
        $span_data->($url, 'graphql.operation.name' => 'Unknown'),
      ],
      [
        "POST $url (query)",
        $span_data->($url, 'graphql.operation.type' => 'query'),
      ],
    ];
  };

  it 'filters the document and variables of GET requests' => sub {
    my $server = server({ data => {} });
    my $url = $server->url('/graphql');

    GraphQL::Client->new(url => "$url?page=1", method => 'GET')->execute(
      '{ a }',
      { id => 1 },
    );

    is_deeply $spans->(), [
      [
        "GET $url (query)",
        $span_data->(
          "$url?page=[Filtered]&query=[Filtered]&variables=[Filtered]",
          'http.request.method' => 'GET',
          'http.query' => '?page=[Filtered]&query=[Filtered]&variables=[Filtered]',
          'graphql.operation.type' => 'query',
        ),
      ],
    ];
  };

  it 'adds the document with send_default_pii, never the variables' => sub {
    $init->(send_default_pii => 1);
    my $server = server({ data => {} });
    my $url = $server->url('/graphql');

    GraphQL::Client->new(url => $url)->execute(QUERY, VARIABLES);

    my $data =
      $span_data->(
        $url,
        'graphql.operation.name' => 'GetUser',
        'graphql.operation.type' => 'query',
        'graphql.document' => QUERY,
      );
    is_deeply [$spans->(), Sentry::Scope->get_isolation_scope->breadcrumbs],
      [
        [["POST $url (query GetUser)", $data]],
        [
          $graphql_breadcrumb->(
            $url,
            'info',
            'http.response.body.size' => length encode_json({ data => {} }),
            operation_name => 'GetUser',
            operation_type => 'query',
          ),
        ],
      ];
  };

  describe 'a request whose response has errors' => sub {
    my ($server, $url);
    before each => sub {
      $server = server({ errors => ERRORS, data => undef });
      $url = $server->url('/graphql');
    };
    after each => sub { $server->stop };

    # Runs $code in the scopes of a unit of work of its own, e.g. a request
    # the application serves, and returns them
    my $unit = sub ($code) {
      return Sentry::Scope->with_isolation_scope(sub ($isolation) {
        $code->();
        return [$isolation, Sentry::Scope->get_current_scope];
      });
    };
    my $in_unit = sub ($scopes, $code) {
      return Sentry::Scope->use_scopes($scopes->@*, $code);
    };
    my $capture = sub ($exception) {
      Sentry::Scope->get_current_scope->capture_exception($exception);
    };
    my $graphql_breadcrumbs = sub ($scopes) {
      return $in_unit->($scopes, sub {
        return [
          grep {
            $_->{type} eq 'graphql'
          } Sentry::Scope->get_isolation_scope->breadcrumbs->@*,
        ];
      });
    };

    # Of a request whose HTTP request was recorded, else of the operation
    my $breadcrumb = sub (%data) {
      return $graphql_breadcrumb->(
        $url,
        'error',
        'http.response.body.size' => length encode_json({
          errors => ERRORS,
          data => undef,
        }),
        operation_name => 'GetUser',
        operation_type => 'query',
        %data,
      );
    };
    my $operation_breadcrumb = {
      timestamp => EPOCH,
      type => 'graphql',
      category => 'query',
      level => 'error',
      data => { operation_name => 'GetUser', operation_type => 'query' },
    };
    my $graphql_request = sub (%request) {
      { api_target => 'graphql', method => 'POST', url => $url, %request }
    };

    # What the events of the unit of work get; undef leaves a field out
    my $graphql_context = sub (%context) {
      my %all = (
        method => 'POST',
        url => $url,
        operation_name => 'GetUser',
        operation_type => 'query',
        status_code => 200,
        %context,
      );
      return { map { defined $all{$_} ? ($_ => $all{$_}) : () } keys %all };
    };
    my $app_error = {
      type => 'Error',
      value => 'app failed',
      mechanism => { type => 'generic', handled => json_true },
    };

    it 'creates no event; errors of its unit of work get it as context' => sub {
      my $response;
      my $scopes =
        $unit->(sub {
          $response = GraphQL::Client->new(url => "$url?token=abc")->execute(
            QUERY,
            VARIABLES,
          );
        });
      my $sent_by_call = $transport->events_sent;
      $in_unit->($scopes, sub { $capture->("app failed\n") });
      $unit->(sub { $capture->("next request failed\n") });

      is_deeply
        [
          $response,
          $sent_by_call,
          $graphql_breadcrumbs->($scopes),
          $events->(),
        ],
        [
          { errors => ERRORS, data => undef },
          [],
          [$breadcrumb->('http.query' => '?token=[Filtered]')],
          [
            {
              exception => $app_error,
              request => undef,
              response => undef,
              graphql => $graphql_context->(query_string => 'token=[Filtered]'),
            },
            {
              exception => { $app_error->%*, value => 'next request failed' },
              request => undef,
              response => undef,
              graphql => undef,
            },
          ],
        ];
    };

    describe 'with capture_failed_requests' => sub {
      my $graphql_error = {
        type => 'GraphQLClientError',
        value => 'GraphQL request failed: query GetUser',
        mechanism => {
          type => 'auto.graphql.graphql_client',
          handled => json_true,
        },
      };

      it 'captures an event of its own' => sub {
        $init->(capture_failed_requests => 1);
        my $scopes =
          $unit->(sub {
            GraphQL::Client->new(url => $url)->execute(QUERY, VARIABLES);
          });
        $in_unit->($scopes, sub { $capture->("app failed\n") });

        is_deeply
          [
            $events->(),
            $transport->events_sent->[0]{fingerprint},
            $transport->events_sent->[0]{exception}{values}[0]{stacktrace}{snapshot},
          ],
          [
            [
              {
                exception => $graphql_error,
                request => $graphql_request->(),
                response => { type => 'response', status_code => 200 },
                graphql => undef,
              },
              {
                exception => $app_error,
                request => undef,
                response => undef,
                graphql => $graphql_context->(),
              },
            ],
            ['GetUser', 'query', '200'],
            json_true,
          ];
      };

      it 'adds the response with send_default_pii' => sub {
        $init->(capture_failed_requests => 1, send_default_pii => 1);
        $unit->(sub { GraphQL::Client->new(url => $url)->execute(QUERY) });

        is_deeply $events->(), [
          {
            exception => $graphql_error,
            request => $graphql_request->(data => {
              query => QUERY,
              operationName => 'GetUser',
            }),
            response => {
              type => 'response',
              status_code => 200,
              data => { errors => ERRORS, data => undef },
            },
            graphql => undef,
          },
        ];
      };

      it 'filters the response like the variables' => sub {
        $init->(capture_failed_requests => 1, send_default_pii => 1);
        my $secret = server({
          errors => ERRORS,
          data => { user => { name => 'Ada', password => 'secret' } },
        });
        my $secret_url = $secret->url('/graphql');
        my $scopes =
          $unit->(sub {
            GraphQL::Client->new(url => $secret_url)->execute('{ user }');
          });
        $in_unit->($scopes, sub { $capture->("app failed\n") });

        my $response = {
          errors => ERRORS,
          data => { user => { name => 'Ada', password => '[Filtered]' } },
        };
        is_deeply $events->(), [
          {
            exception => {
              $graphql_error->%*,
              value => 'GraphQL request failed: query',
            },
            request => $graphql_request->(url => $secret_url, data => {
              query => '{ user }',
            }),
            response => {
              type => 'response',
              status_code => 200,
              data => $response,
            },
            graphql => undef,
          },
          {
            exception => $app_error,
            request => undef,
            response => undef,
            graphql => $graphql_context->(
              url => $secret_url,
              operation_name => undef,
              data => { query => '{ user }' },
              response => $response,
            ),
          },
        ];
      };

      it 'leaves out a response above max_request_body_size' => sub {
        $init->(
          capture_failed_requests => 1,
          send_default_pii => 1,
          max_request_body_size => 'small',
        );
        my $big = server({ errors => [{ message => 'x' x 1000 }] });
        my $big_url = $big->url('/graphql');
        my $scopes =
          $unit->(sub {
            GraphQL::Client->new(url => $big_url)->execute('{ a }');
          });
        $in_unit->($scopes, sub { $capture->("app failed\n") });

        is_deeply $events->(), [
          {
            exception => {
              $graphql_error->%*,
              value => 'GraphQL request failed: query',
            },
            request => $graphql_request->(url => $big_url, data => {
              query => '{ a }',
            }),
            response => { type => 'response', status_code => 200 },
            graphql => undef,
          },
          {
            exception => $app_error,
            request => undef,
            response => undef,
            graphql => $graphql_context->(
              url => $big_url,
              operation_name => undef,
              data => { query => '{ a }' },
            ),
          },
        ];
      };

      # E.g. one scrubbing its own way. before_send gets a copy anyway, made
      # by the normalizer.
      it 'gives each event data of its own for processors to change' => sub {
        my $response;
        $init->(capture_failed_requests => 1, send_default_pii => 1);
        Sentry::Scope::add_global_event_processor(sub ($event, $) {
          my ($data, $response) = $event->{contexts}{graphql_request}
            ? $event->{contexts}{graphql_request}->@{qw(data response)}
            : ($event->{request}{data}, $event->{contexts}{response}{data});
          push $data->{variables}{changed}->@*, 1;
          push $response->{errors}->@*, 'changed';
          return $event;
        });
        my $scopes =
          $unit->(sub {
            $response = GraphQL::Client->new(url => $url)->execute(
              QUERY,
              VARIABLES,
            );
          });
        $in_unit->($scopes, sub { $capture->("app failed\n") });
        $in_unit->($scopes, sub { $capture->("app failed\n") });

        my $data = {
          query => QUERY,
          operationName => 'GetUser',
          variables => { id => 1, password => '[Filtered]', changed => [1] },
        };
        my $changed = { errors => [ERRORS->@*, 'changed'], data => undef };
        my $app_event = {
          exception => $app_error,
          request => undef,
          response => undef,
          graphql => $graphql_context->(data => $data, response => $changed),
        };
        is_deeply [$response, $events->()],
          [
            { errors => ERRORS, data => undef },
            [
              {
                exception => $graphql_error,
                request => $graphql_request->(data => $data),
                response => {
                  type => 'response',
                  status_code => 200,
                  data => $changed,
                },
                graphql => undef,
              },
              $app_event,
              $app_event,
            ],
          ];
      };

      # GraphQL::Client reports any other status as errors of the response.
      # The title tells such a failure of the transport from errors of a
      # response with success, which group apart.
      it 'captures one event of a request answered with a 5xx' => sub {
        $init->(capture_failed_requests => 1);
        my $failing = server({ errors => ERRORS }, '500 Internal Server Error');
        $unit->(sub {
          GraphQL::Client->new(url => $failing->url('/graphql'))->execute(
            QUERY,
          );
        });

        is_deeply $events->(), [
          {
            exception => {
              $graphql_error->%*,
              value =>
                'GraphQL request failed from ' .
                ($failing->url('') =~ s{/\z}{}r) .
                ' (HTTP 500)',
            },
            request => $graphql_request->(url => $failing->url('/graphql')),
            response => { type => 'response', status_code => 500 },
            graphql => undef,
          },
        ];
      };

      # A timeout or a refused connection is no error of the response
      it 'titles and groups a request without response apart' => sub {
        $init->(capture_failed_requests => 1);
        my $gone = server({});
        my $gone_url = $gone->url('/graphql');
        my $gone_server = $gone->url('') =~ s{/\z}{}r;
        $gone->stop;
        $unit->(sub { GraphQL::Client->new(url => $url)->execute(QUERY) });
        $unit->(sub { GraphQL::Client->new(url => $gone_url)->execute(QUERY) });

        is_deeply
          [
            map {
              [$_->{exception}{values}[0]{value}, $_->{fingerprint}]
            } $transport->events_sent->@*,
          ],
          [
            [
              'GraphQL request failed: query GetUser',
              ['GetUser', 'query', '200'],
            ],
            [
              "GraphQL request failed from $gone_server (no response)",
              ['GraphQLClientError', $gone_server, 'no response'],
            ],
          ];
      };

      # An outage of the backend fails every operation: one issue per server
      # and status, as failed HTTP requests
      it 'groups failures of the backend by server and status' => sub {
        $init->(capture_failed_requests => 1);
        my $down = server({ errors => ERRORS }, '502 Bad Gateway', 2);
        my $gone = server({});
        my $gone_url = $gone->url('/graphql');
        $gone->stop;
        for my $endpoint ($down->url('/graphql'), $gone_url) {
          for my $query (QUERY, 'query GetOrder { order { id } }') {
            $unit->(sub {
              GraphQL::Client->new(url => $endpoint)->execute($query);
            });
          }
        }
        my ($down_server, $gone_server) =
          map { $_->url('') =~ s{/\z}{}r } $down, $gone;

        is_deeply
          [
            map {
              [$_->{exception}{values}[0]{value}, $_->{fingerprint}]
            } $transport->events_sent->@*,
          ],
          [
            ([
              "GraphQL request failed from $down_server (HTTP 502)",
              ['GraphQLClientError', $down_server, '502'],
            ]) x 2,
            ([
              "GraphQL request failed from $gone_server (no response)",
              ['GraphQLClientError', $gone_server, 'no response'],
            ]) x 2,
          ];
      };

      it 'gives the failed HTTP request of its unit of work its own request' => sub {
        $init->(capture_failed_requests => 1);
        my $other = Local::HttpServer->start(
          "HTTP/1.1 503 No\r\n" .
            "Content-Length: 0\r\nConnection: close\r\n\r\n",
        );
        $unit->(sub {
          GraphQL::Client->new(url => $url)->execute(QUERY);
          HTTP::Tiny->new->get($other->url('/other'));
        });
        $other->requests;

        is_deeply $events->(), [
          {
            exception => $graphql_error,
            request => $graphql_request->(),
            response => { type => 'response', status_code => 200 },
            graphql => undef,
          },
          {
            exception => {
              type => 'HTTPClientError',
              value =>
                'HTTP Client Error with status code: 503 from ' .
                ($other->url('') =~ s{/\z}{}r),
              mechanism => {
                type => 'auto.http.http_tiny',
                handled => json_true,
              },
            },
            request => { method => 'GET', url => $other->url('/other') },
            response => {
              type => 'response',
              status_code => 503,
              body_size => 0,
            },
            graphql => undef,
          },
        ];
      };

      it 'gives its own event its own request, not an earlier one' => sub {
        $init->(capture_failed_requests => 1);
        my $again = server({ errors => ERRORS, data => undef });
        $unit->(sub {
          GraphQL::Client->new(url => $url)->execute(QUERY);
          GraphQL::Client->new(url => $again->url('/graphql'))->execute(QUERY);
        });

        my $event = {
          exception => $graphql_error,
          request => $graphql_request->(),
          response => { type => 'response', status_code => 200 },
          graphql => undef,
        };
        is_deeply $events->(), [
          $event,
          {
            $event->%*,
            request => $graphql_request->(url => $again->url('/graphql')),
          },
        ];
      };

      # As failed HTTP requests: retries make no events of their own
      it 'captures a failure once per unit of work' => sub {
        $init->(capture_failed_requests => 1);
        my $failing = server({ errors => ERRORS, data => undef }, '200 OK', 3);
        my $execute = sub ($query) {
          GraphQL::Client->new(url => $failing->url('/graphql'))->execute(
            $query,
          );
        };
        my $down = server({ errors => ERRORS }, '502 Bad Gateway');
        $unit->(sub {
          $execute->(QUERY);
          $execute->(QUERY);
          $execute->('query GetOrder { order { id } }');
          GraphQL::Client->new(url => $down->url('/graphql'))->execute(QUERY);
        });

        is_deeply
          [
            [map { $_->{exception}{value} } $events->()->@*],
            $transport->discarded_events,
          ],
          [
            [
              'GraphQL request failed: query GetUser',
              'GraphQL request failed: query GetOrder',
              'GraphQL request failed from ' .
                ($down->url('') =~ s{/\z}{}r) .
                ' (HTTP 502)',
            ],
            [
              {
                reason => 'event_processor',
                category => 'error',
                quantity => 1,
              },
            ],
          ];
      };

      it 'captures none to other URLs than failed_request_targets' => sub {
        $init->(capture_failed_requests => 1, failed_request_targets => [
          'api.example.com',
        ]);
        $unit->(sub { GraphQL::Client->new(url => $url)->execute(QUERY) });

        is_deeply $transport->events_sent, [];
      };
    };

    it 'thrown with unpack, gives its exception the context' => sub {
      my $error;
      my $scopes =
        $unit->(sub {
          $error = eval {
            GraphQL::Client->new(url => $url, unpack => 1)->execute(QUERY);
            1;
          }
            ? undef
            : $@;
        });
      my $sent_by_call = $transport->events_sent;
      $in_unit->($scopes, sub { $capture->($error) });

      is_deeply [ref $error, $sent_by_call, $events->()],
        [
          'GraphQL::Client::Error',
          [],
          [
            {
              exception => {
                type => 'GraphQL::Client::Error',
                value => 'no such user',
                mechanism => { type => 'generic', handled => json_true },
              },
              request => undef,
              response => undef,
              graphql => $graphql_context->(),
            },
          ],
        ];
    };

    # The request served, e.g. by Plack::Middleware::Sentry::SDK
    it 'leaves the request of the event alone' => sub {
      my $scopes =
        $unit->(sub { GraphQL::Client->new(url => $url)->execute(QUERY) });
      $in_unit->($scopes, sub {
        Sentry::Scope->get_current_scope->capture_event({
          message => 'app failed',
          request => {
            url => 'https://app.example.com/users',
            method => 'GET',
            headers => { Accept => 'text/html' },
          },
        });
      });

      my $event = $transport->events_sent->[0];
      is_deeply [$event->{request}, $event->{contexts}{graphql_request}],
        [
          {
            url => 'https://app.example.com/users',
            method => 'GET',
            headers => { Accept => 'text/html' },
          },
          $graphql_context->(),
        ];
    };

    it 'leaves a context of the same name to the application' => sub {
      my $scopes =
        $unit->(sub { GraphQL::Client->new(url => $url)->execute(QUERY) });
      $in_unit->($scopes, sub {
        Sentry::Scope->get_current_scope->set_context(graphql_request => {
          mine => 1,
        });
        $capture->("app failed\n");
      });

      is_deeply $events->(), [
        {
          exception => $app_error,
          request => undef,
          response => undef,
          graphql => { mine => 1 },
        },
      ];
    };

    it 'adds document, variables and errors with send_default_pii' => sub {
      $init->(send_default_pii => 1);
      my $scopes =
        $unit->(sub {
          GraphQL::Client->new(url => $url)->execute(QUERY, VARIABLES);
        });
      $in_unit->($scopes, sub { $capture->("app failed\n") });

      is_deeply [$graphql_breadcrumbs->($scopes), $events->()],
        [
          [$breadcrumb->('graphql.errors' => ['no such user'])],
          [
            {
              exception => $app_error,
              request => undef,
              response => undef,
              graphql => $graphql_context->(
                data => {
                  query => QUERY,
                  operationName => 'GetUser',
                  variables => { id => 1, password => '[Filtered]' },
                },
                response => { errors => ERRORS, data => undef },
              ),
            },
          ],
        ];
    };

    # The client applying the integration is the one capturing, not the
    # one in effect: e.g. a client of its own for one kind of events
    it 'not to events of a client without the integration' => sub {
      my $other = Sentry::Client->new(transport => $transport, options => {
        dsn => 'https://public@o42.ingest.example.com/1',
        integrations => [@integrations],
        disabled_integrations => ['Sentry::Integration::GraphQLClient'],
      });
      my $scopes =
        $unit->(sub { GraphQL::Client->new(url => $url)->execute(QUERY) });
      $in_unit->($scopes, sub {
        $other->capture_exception(
          "app failed\n",
          undef,
          Sentry::Scope->get_current_scope,
        );
      });

      is_deeply $events->(), [
        {
          exception => $app_error,
          request => undef,
          response => undef,
          graphql => undef,
        },
      ];
    };

    it 'is forgotten once a later request succeeds' => sub {
      my $ok = server({ data => {} });
      my $scopes =
        $unit->(sub {
          GraphQL::Client->new(url => $url)->execute(QUERY);
          GraphQL::Client->new(url => $ok->url('/graphql'))->execute(QUERY);
        });
      $in_unit->($scopes, sub { $capture->("app failed\n") });

      is_deeply $events->(), [
        {
          exception => $app_error,
          request => undef,
          response => undef,
          graphql => undef,
        },
      ];
    };

    it 'includes errors of the transport' => sub {
      my $failing = server({ errors => ERRORS }, '500 Internal Server Error');
      my $failing_url = $failing->url('/graphql');
      my $scopes =
        $unit->(sub {
          GraphQL::Client->new(url => $failing_url)->execute('{ a }');
        });
      $in_unit->($scopes, sub { $capture->("app failed\n") });

      is_deeply [$graphql_breadcrumbs->($scopes), $events->()],
        [
          [
            $graphql_breadcrumb->(
              $failing_url,
              'error',
              'http.response.status_code' => 500,
              'http.response.body.size' => length encode_json({
                errors => ERRORS,
              }),
              operation_type => 'query',
            ),
          ],
          [
            {
              exception => $app_error,
              request => undef,
              response => undef,
              graphql => $graphql_context->(
                url => $failing_url,
                status_code => 500,
                operation_name => undef,
              ),
            },
          ],
        ];
    };

    it 'not when unpacked data has a field named errors' => sub {
      my $data = server({ data => { errors => [{ message => 'a field' }] } });
      my $scopes =
        $unit->(sub {
          GraphQL::Client->new(
            url => $data->url('/graphql'),
            unpack => 1,
          )->execute('{ errors { message } }');
        });
      $in_unit->($scopes, sub { $capture->("app failed\n") });

      my $body = { data => { errors => [{ message => 'a field' }] } };
      is_deeply [$graphql_breadcrumbs->($scopes), $events->()],
        [
          [
            $graphql_breadcrumb->(
              $data->url('/graphql'),
              'info',
              'http.response.body.size' => length encode_json($body),
              operation_type => 'query',
            ),
          ],
          [
            {
              exception => $app_error,
              request => undef,
              response => undef,
              graphql => undef,
            },
          ],
        ];
    };

    describe 'with a transport returning Futures' => sub {
      return if !$Has_future;

      my $execute = sub ($result, %args) {
        return GraphQL::Client->new(
          url => $url,
          transport => Local::FutureTransport->new(
            result => $result,
            method => 'POST',
          ),
          %args,
        )->execute(QUERY, VARIABLES);
      };

      it 'records the errors it is done with in the scopes of the call' => sub {
        my $result = Future->new;
        my $future;
        my $scopes = $unit->(sub { $future = $execute->($result) });
        $result->done({ response => { errors => ERRORS } });
        $in_unit->($scopes, sub { $capture->("app failed\n") });

        is_deeply [$future->get, $graphql_breadcrumbs->($scopes), $events->()],
          [
            { errors => ERRORS },
            [$operation_breadcrumb],
            [
              {
                exception => $app_error,
                request => undef,
                response => undef,
                graphql => $graphql_context->(status_code => undef),
              },
            ],
          ];
      };

      it 'records the errors it fails with' => sub {
        my $future;
        my $scopes =
          $unit->(sub {
            $future =
              $execute->(
                Future->done({ response => { errors => ERRORS } }),
                unpack => 1,
              );
          });
        $in_unit->($scopes, sub { $capture->("app failed\n") });

        is_deeply
          [
            [$future->failure]->[1],
            $graphql_breadcrumbs->($scopes),
            $events->(),
          ],
          [
            'graphql',
            [$operation_breadcrumb],
            [
              {
                exception => $app_error,
                request => undef,
                response => undef,
                graphql => $graphql_context->(status_code => undef),
              },
            ],
          ];
      };
    };
  };

  it 'keeps nothing of a request once it is recorded' => sub {
    my $server = server({ data => {} });
    my $client = GraphQL::Client->new(url => $server->url('/graphql'));
    my $variables = { password => 'secret' };
    weaken(my $weak = $variables);

    $client->execute(QUERY, $variables);
    undef $variables;

    is $weak, undef;
  };

  it 'leaves wrong calls to GraphQL::Client' => sub {
    my $call = sub () {
      my $client = GraphQL::Client->new(url => 'http://127.0.0.1:1/graphql');
      local $@;
      return eval {
        $client->execute;
        1;
      }
        ? undef
        : $@;
    };
    my $error = $call->();
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => { default_integrations => 0 }),
    );

    is_deeply [$error, $transport->events_sent], [$call->(), []];
  };
};

runtests;
