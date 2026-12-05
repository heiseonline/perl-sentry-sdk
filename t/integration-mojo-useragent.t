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
use Sentry::Transport::Memory;
use Local::Recorded              qw(attributes_of sent_spans start_root_span);
use Sentry::Integration::Patcher qw(restore_all);

# The URL contains the random port of the test server
sub http_data ($breadcrumb) {
  return { $breadcrumb->{data}->%*, url => 'URL' };
}

# The spans sent of the root span
sub children ($root) {
  return [grep { ($_->{parent_span_id} // '') eq $root->span_id }
      sent_spans()->@*];
}

describe 'Sentry::Integration::MojoUserAgent' => sub {
  my $ua;
  my $span;

  before each => sub {
    Sentry::Scope->_reset;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => {
        traces_sample_rate => 1,
        transport          => Sentry::Transport::Memory->new,
      }
    ));

    Sentry::Integration::MojoUserAgent->new->setup_once;

    my $app = Mojolicious->new;
    $app->log->level('fatal');
    $app->routes->get(
      '/created' => sub ($c) {
        $c->render(text => 'ok', status => HTTP_CREATED);
      }
    );
    $ua = Mojo::UserAgent->new;
    $ua->server->app($app);

    $span = start_root_span();
  };

  after each => sub {
    restore_all();
  };

  it 'records blocking requests' => sub {
    $ua->get('/created');

    my ($child) = children($span)->@*;
    is_deeply [
      http_data(Sentry::Scope->get_isolation_scope->breadcrumbs->[0]),
      $child->{status}, defined $child->{end_timestamp}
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

    my ($child) = children($span)->@*;
    is_deeply [$error, $child->{status}, defined $child->{end_timestamp}],
      ["refused\n", 'error', !!1];
  };

  # Relative: the request goes to the application's own server
  it 'records the query apart from the URL' => sub {
    $ua->get('/created?token=abc&page=2');

    my $data = {
      url                         => '/created',
      'http.query'                => 'token=[Filtered]&page=2',
      'http.request.method'       => 'GET',
      'http.response.status_code' => HTTP_CREATED,
    };
    is_deeply [
      Sentry::Scope->get_isolation_scope->breadcrumbs->[0]{data},
      children($span)->[0]{name},
      attributes_of(children($span)->[0]),
      ],
      [$data, 'GET /created', { %$data, 'http.response_content_length' => 2 }];
  };

  describe 'non-blocking requests' => sub {
    my $request_scope;
    my $span_sent_before_response;

    before each => sub {
      Sentry::Scope->with_isolation_scope(sub ($scope) {
        $request_scope = $scope;
        $ua->get(
          '/created' => sub ($ua, $tx) {
            Mojo::IOLoop->stop;
          }
        );
        $span_sent_before_response = !!children($span)->@*;
      });

      Mojo::IOLoop->start;
    };

    it 'finishes the span when the response arrives' => sub {
      my ($child) = children($span)->@*;
      is_deeply [
        $span_sent_before_response, $child->{status},
        defined $child->{end_timestamp}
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
