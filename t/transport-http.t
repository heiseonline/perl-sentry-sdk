use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Capture::Tiny 'capture_stderr';
use Mock::Mojo::Response;
use Mock::Mojo::UserAgent;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojolicious;
use Sentry::DSN;
use Sentry::Transport::Http;
use Test::Spec;

sub sentry_url ($dsn) {
  return Sentry::Transport::Http->new(dsn => Sentry::DSN->parse($dsn))
    ->_sentry_url;
}

sub transport_with ($http) {
  my $transport = Sentry::Transport::Http->new(
    dsn => Sentry::DSN->parse('http://key@sentry.example.com/1'));
  $transport->_http($http);
  return $transport;
}

describe 'Sentry::Transport::Http' => sub {
  before each => sub {
    Sentry::Transport::Http->_reset_state;
  };

  describe '_sentry_url' => sub {
    it 'builds the API URL' => sub {
      is sentry_url('https://key@sentry.example.com/42'),
        'https://sentry.example.com/api/42';
    };

    it 'keeps the path prefix of the DSN' => sub {
      is sentry_url('https://key@example.com:9000/sentry/42'),
        'https://example.com:9000/sentry/api/42';
    };
  };

  describe 'send()' => sub {
    my $http;
    my $transport;

    before each => sub {
      $http      = Mock::Mojo::UserAgent->new;
      $transport = transport_with($http);
    };

    it 'sends events' => sub {
      $http->next_response(Mock::Mojo::Response->new(json => { id => 'x' }));

      is_deeply [$transport->send({ message => 'hi' }),
        $http->requests->[0]{url}],
        [{ id => 'x' }, 'http://sentry.example.com/api/1/store/'];
    };

    it 'suspends sending with growing delays after failures' => sub {
      $http->next_response(Mock::Mojo::Response->new(code => 503));
      my $stderr = capture_stderr {
        $transport->send({});
        $transport->send({});
      };

      is scalar $http->requests->@*, 1;
      like $stderr, qr/503, suspending/;
    };

    it 'suspends sending as long as the rate limit says' => sub {
      my $response = Mock::Mojo::Response->new(code => 429, is_error => 1);
      $response->headers->header('Retry-After' => 3600);
      $http->next_response($response);

      my $stderr = capture_stderr {
        $transport->send({});
        $transport->send({});
      };

      is scalar $http->requests->@*, 1;
      like $stderr, qr/Rate limited/;
    };

    it 'reads X-Sentry-Rate-Limits' => sub {
      my $headers = Mojo::Headers->new;
      $headers->header('X-Sentry-Rate-Limits' => '120:error:org, 60::key');

      is Sentry::Transport::Http::_retry_after($headers), 120;
    };

    it 'shares the suspension between transports' => sub {
      $http->next_response(Mock::Mojo::Response->new(code => undef));
      capture_stderr { $transport->send({}) };

      my $other_http = Mock::Mojo::UserAgent->new;
      transport_with($other_http)->send({});

      is scalar $other_http->requests->@*, 0;
    };
  };

  describe 'in a running event loop' => sub {
    it 'sends in the background and flushes pending events' => sub {
      my @received;
      my $app = Mojolicious->new;
      $app->log->level('fatal');
      $app->routes->post(
        '/api/1/store' => sub ($c) {
          push @received, $c->req->json;
          $c->render(json => { id => 'x' });
        }
      );
      my $daemon = Mojo::Server::Daemon->new(
        app    => $app,
        listen => ['http://127.0.0.1'],
        silent => 1,
      )->start;
      my $port      = $daemon->ports->[0];
      my $transport = Sentry::Transport::Http->new(
        dsn => Sentry::DSN->parse("http://key\@127.0.0.1:$port/1"));

      my $result;
      Mojo::IOLoop->next_tick(sub {
        $result = $transport->send({ message => 'in loop' });
        Mojo::IOLoop->stop;
      });
      Mojo::IOLoop->start;
      my $received_before_flush = scalar @received;

      my $flushed = Sentry::Transport::Http->flush(5);

      is_deeply [$result, $received_before_flush, $flushed, \@received],
        [undef, 0, 1, [{ message => 'in loop' }]];
    };
  };
};

runtests;
