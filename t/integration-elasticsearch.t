use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  plan skip_all => 'Search::Elasticsearch not installed'
    if !eval { require Search::Elasticsearch; 1 };
}

use File::Spec ();
use Fixture::Elasticsearch;
use Local::HttpServer;
use Local::Client   qw(init_db_client);
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Local::Scopes   qw(fresh_scopes);
use Sentry::Integration::Elasticsearch;
use Sentry::Scope;
use Sentry::Transport::Memory;

# A client keeping the spans it sends
sub init_client (%options) {
  init_db_client(
    traces_sample_rate => 1,
    transport          => Sentry::Transport::Memory->new,
    %options
  );
  return;
}

# The spans sent but the root, in the order they ended
sub children () {
  return [grep { !$_->{is_segment} } sent_spans()->@*];
}

Sentry::Integration::Elasticsearch->new->setup_once;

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
  my $client_of = sub ($server) {
    return Search::Elasticsearch->new(
      nodes    => '127.0.0.1:' . $server->port,
      cxn      => 'HTTPTiny',
      cxn_pool => 'Static::NoPing',
    );
  };

  before each => sub {
    fresh_scopes();
    init_client();
    start_root_span();
  };

  my $recorded = sub {
    return [
      map { [
        $_->{attributes}{'sentry.op'}, $_->{name},
        attributes_of($_),             $_->{status}
      ] } children()->@*
    ];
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
      'sentry.status_code'        => '200',
      'sentry.domain'             => ',articles,',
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
            'sentry.domain'       => ',users,',
            'db.operation.name'   => 'source',
            'http.request.method' => 'GET'
          },
          'ok'
        ],
      ];
  };

  # Span names are not scrubbed on the server
  it 'shows ids with send_default_pii, not in names' => sub {
    init_client(send_default_pii => 1);
    start_root_span();
    my $server
      = Local::HttpServer->start(response('200 OK', '{"found":true}'));
    $client_of->($server)->get(index => 'articles', id => '4711');
    $server->requests;

    is_deeply [map { [$_->{name}, $_->{attributes}{'url.path'}] }
        children()->@*], [['GET /articles/_doc/*', '/articles/_doc/4711']];
  };

  it 'names the code of slow requests' => sub {
    init_client(
      enable_db_query_source       => 1,
      db_query_source_threshold_ms => 0
    );
    start_root_span();
    my $server
      = Local::HttpServer->start(response('200 OK', '{"found":true}'));
    my $es = $client_of->($server);
    Fixture::Elasticsearch::article($es, '4711');
    $server->requests;

    my %data = children()->[0]{attributes}->%*;
    my %code = map { ($_ => $data{$_}) } grep {/^code\./} keys %data;
    is_deeply \%code,
      {
        'code.file.path' =>
        File::Spec->abs2rel($INC{'Fixture/Elasticsearch.pm'}),
        'code.line.number'   => 9,
        'code.function.name' => 'Fixture::Elasticsearch::article',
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
      map { [$_->{status}, $_->{attributes}{'http.response.status_code'}] }
        children()->@*
      ],
      ['Search::Elasticsearch::Error::Request', ['error', 400], ['error', 404]];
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
