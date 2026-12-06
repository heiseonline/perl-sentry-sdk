use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Local::HttpStatus qw(HTTP_CREATED);
use Local::Match      qw(is_matching timestamp);
use Local::Recorded
  qw(attributes_of http_attributes sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Mojo::IOLoop;
use Mojo::UserAgent;
use Mojolicious;
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::MojoUserAgent;
use Sentry::Transport::Memory;
use Sentry::Instrumentation::Patcher qw(restore_all);

# The breadcrumb of a request to the application's own server (relative)
sub http_crumb (%data) {
  return {
    type      => 'http',
    category  => 'http',
    timestamp => timestamp(),
    data      => {
      url                         => '/created',
      'http.request.method'       => 'GET',
      'http.response.status_code' => HTTP_CREATED,
      %data,
    },
  };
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
    fresh_scopes(Sentry::Client->new(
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
    is_matching [
      Sentry::Scope->get_isolation_scope->breadcrumbs, $child->{status},
      $child->{end_timestamp}
      ],
      [[http_crumb()], 'ok', timestamp()];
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
    my ($child) = children($span)->@*;
    is_matching [
      Sentry::Scope->get_isolation_scope->breadcrumbs, $child->{name},
      attributes_of($child),
      ],
      [
        [http_crumb(%$data)],
        'GET /created', http_attributes($data, 'http.response.body.size' => 2)
      ];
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
      is_matching [
        $request_scope->breadcrumbs,
        Sentry::Scope->get_isolation_scope->breadcrumbs,
        ],
        [[http_crumb()], []];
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
