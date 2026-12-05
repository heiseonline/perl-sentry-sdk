use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  plan skip_all => 'Search::Elasticsearch not installed'
    if !eval { require Search::Elasticsearch; 1 };
}

use Local::HttpServer;
use Local::Client qw(init_db_client);
use Local::Scopes qw(fresh_scopes);
use Sentry::Integration::Elasticsearch;
use Sentry::Scope;
use Sentry::Tracing::Span;

Sentry::Integration::Elasticsearch->new->setup_once(sub { });

sub response ($status, $body) {
  return
      "HTTP/1.1 $status\r\n"
    . "Content-Type: application/json\r\n"
    . "X-Elastic-Product: Elasticsearch\r\n"
    . 'Content-Length: '
    . length($body)
    . "\r\nConnection: close\r\n\r\n$body";
}

describe 'Sentry::Integration::Elasticsearch' => sub {
  my $span;

  my $client_of = sub ($server) {
    return Search::Elasticsearch->new(
      nodes    => '127.0.0.1:' . $server->port,
      cxn      => 'HTTPTiny',
      cxn_pool => 'Static::NoPing',
    );
  };

  before each => sub {
    fresh_scopes();
    init_db_client();
    $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);
  };

  my $recorded = sub {
    return [map { [$_->op, $_->description, $_->data, $_->status] }
        $span->spans->@*];
  };

  it 'records requests, never their body' => sub {
    my $server = Local::HttpServer->start(
      response('200 OK', '{"hits":{"hits":[]}}'),
      response('200 OK', '{"_id":"4711","found":true}'),
      response('200 OK', '{"_id":"jane","found":true}'),
    );
    my $es = $client_of->($server);
    $es->search(
      index => 'articles',
      body  => { query => { match_all => {} } }
    );
    $es->get(index => 'articles', id => '4711');
    $es->get_source(index => 'users', id => 'jane');
    $server->requests;

    my %data = (
      'db.system.name'            => 'elasticsearch',
      'db.collection.name'        => 'articles',
      'server.address'            => '127.0.0.1',
      'server.port'               => $server->port,
      'http.response.status_code' => 200,
    );
    is_deeply $recorded->(),
      [
        [
          'db',
          'GET /articles/_search',
          {
            %data,
            'db.operation.name'   => 'search',
            'http.request.method' => 'GET'
          },
          'ok'
        ],
        [
          'db',
          'GET /articles/_doc/*',
          {
            %data,
            'db.operation.name'   => 'doc',
            'http.request.method' => 'GET'
          },
          'ok'
        ],
        [
          'db',
          'GET /users/_source/*',
          {
            %data,
            'db.collection.name'  => 'users',
            'db.operation.name'   => 'source',
            'http.request.method' => 'GET'
          },
          'ok'
        ],
      ];
  };

  it 'shows ids with send_default_pii' => sub {
    init_db_client(send_default_pii => 1);
    my $server
      = Local::HttpServer->start(response('200 OK', '{"found":true}'));
    $client_of->($server)->get(index => 'articles', id => '4711');
    $server->requests;

    is_deeply [map { $_->description } $span->spans->@*],
      ['GET /articles/_doc/4711'];
  };

  it 'names the code of slow requests' => sub {
    init_db_client(
      enable_db_query_source       => 1,
      db_query_source_threshold_ms => 0
    );
    my $server
      = Local::HttpServer->start(response('200 OK', '{"found":true}'));
    my $es   = $client_of->($server);
    my $line = __LINE__ + 1;
    $es->get(index => 'articles', id => '4711');
    $server->requests;

    my %data = $span->spans->[0]->data->%*;
    my %code = map { ($_ => $data{$_}) } grep {/^code\./} keys %data;
    is_deeply \%code,
      {
        'code.filepath' => 't/integration-elasticsearch.t',
        'code.lineno'   => $line,
        'code.function' => 'main::__ANON__',
      };
  };

  it 'takes the status of failed requests and rethrows' => sub {
    my $server = Local::HttpServer->start(
      response('400 Bad Request', '{"error":{"type":"parsing_exception"}}'),
      response('404 Not Found',   '{"found":false}'),
    );
    my $es    = $client_of->($server);
    my $error = eval {
      $es->search(index => 'articles', body => {});
      1;
    } ? undef : $@;
    my $missing = eval { $es->get(index => 'articles', id => '1'); 1 };
    $server->requests;

    is_deeply [
      ref $error,
      map { [$_->status, $_->data->{'http.response.status_code'}] }
        $span->spans->@*
      ],
      [
        'Search::Elasticsearch::Error::Request',
        ['invalid_argument', 400],
        ['not_found',        404]
      ];
  };

  it 'adds breadcrumbs' => sub {
    my $server = Local::HttpServer->start(response('200 OK', '{"count":1}'));
    $client_of->($server)->count(index => 'articles');
    $server->requests;

    is_deeply [map { [$_->{category}, $_->{message}] }
        Sentry::Scope->get_isolation_scope->breadcrumbs->@*],
      [['elasticsearch', 'POST /articles/_count']];
  };
};

runtests;
