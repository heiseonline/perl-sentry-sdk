use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Local::HttpStatus qw(HTTP_CREATED);
use Mojo::IOLoop;
use Mojo::UserAgent;
use Mojolicious;
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::MojoUserAgent;
use Sentry::Tracing::Span;
use Sentry::Integration::Patcher qw(restore_all);

# The URL contains the random port of the test server
sub http_data ($breadcrumb) {
  return { $breadcrumb->{data}->%*, url => 'URL' };
}

describe 'Sentry::Integration::MojoUserAgent' => sub {
  my $ua;
  my $span;

  before each => sub {
    Sentry::Scope->_reset;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new);

    Sentry::Integration::MojoUserAgent->new->setup_once(sub { });

    my $app = Mojolicious->new;
    $app->log->level('fatal');
    $app->routes->get(
      '/created' => sub ($c) {
        $c->render(text => 'ok', status => HTTP_CREATED);
      }
    );
    $ua = Mojo::UserAgent->new;
    $ua->server->app($app);

    $span = Sentry::Tracing::Span->new;
  };

  after each => sub {
    restore_all();
  };

  it 'records blocking requests' => sub {
    Sentry::Scope->get_current_scope->set_span($span);

    $ua->get('/created');

    my ($child) = $span->spans->@*;
    is_deeply [
      http_data(Sentry::Scope->get_isolation_scope->breadcrumbs->[0]),
      $child->status, defined $child->timestamp
      ],
      [
        {
          url                         => 'URL',
          'http.request.method'       => 'GET',
          'http.response.status_code' => HTTP_CREATED
        },
        'ok', 1
      ];
  };

  it 'finishes the span of a blocking request that dies as failed' => sub {
    Sentry::Scope->get_current_scope->set_span($span);
    $ua->on(start => sub (@) { die "refused\n" });

    my $error = eval { $ua->get('/created'); 1 } ? undef : $@;

    my ($child) = $span->spans->@*;
    is_deeply [$error, $child->status, defined $child->timestamp],
      ["refused\n", 'internal_error', !!1];
  };

  # Relative: the request goes to the application's own server
  it 'records the query apart from the URL' => sub {
    Sentry::Scope->get_current_scope->set_span($span);

    $ua->get('/created?token=abc&page=2');

    my $data = {
      url                         => '/created',
      'http.query'                => 'token=[Filtered]&page=2',
      'http.request.method'       => 'GET',
      'http.response.status_code' => HTTP_CREATED,
    };
    is_deeply [
      Sentry::Scope->get_isolation_scope->breadcrumbs->[0]{data},
      $span->spans->[0]->description,
      $span->spans->[0]->data,
      ],
      [$data, 'GET /created', { %$data, 'http.response_content_length' => 2 }];
  };

  describe 'non-blocking requests' => sub {
    my $request_scope;
    my $span_finished_before_response;

    before each => sub {
      Sentry::Scope->with_isolation_scope(sub ($scope) {
        $request_scope = $scope;
        Sentry::Scope->get_current_scope->set_span($span);

        $ua->get(
          '/created' => sub ($ua, $tx) {
            Mojo::IOLoop->stop;
          }
        );
        $span_finished_before_response = defined $span->spans->[0]->timestamp;
      });

      Mojo::IOLoop->start;
    };

    it 'finishes the span when the response arrives' => sub {
      my ($child) = $span->spans->@*;
      is_deeply [
        $span_finished_before_response, $child->status,
        defined $child->timestamp
        ],
        [!!0, 'ok', 1];
    };

    it 'adds the breadcrumb to the isolation scope of the caller' => sub {
      is_deeply [
        (map { http_data($_) } $request_scope->breadcrumbs->@*),
        scalar Sentry::Scope->get_isolation_scope->breadcrumbs->@*,
        ],
        [
          {
            url                         => 'URL',
            'http.request.method'       => 'GET',
            'http.response.status_code' => HTTP_CREATED
          },
          0
        ];
    };
  };

  it 'adds the trace headers, keeping baggage of others' => sub {
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => { dsn => 'https://public@example.com/1' }
    ));
    my $context = Sentry::Scope->get_isolation_scope->propagation_context;

    my $headers
      = $ua->get('/created' =>
        { baggage => 'other=1,sentry-release=old', 'Sentry-Trace' => 'old' })
      ->req->headers;

    is_deeply [$headers->header('sentry-trace'), $headers->header('baggage')],
      [
        join('-', $context->trace_id, $context->span_id),
        'other=1,sentry-environment=production,sentry-public_key=public'
        . sprintf(',sentry-sample_rand=%.6f', $context->sample_rand)
        . ',sentry-trace_id='
        . $context->trace_id
      ];
  };
};

runtests;
