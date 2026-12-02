use Mojo::File ();
# curfile is missing in Mojolicious 8
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Mock::Mojo::Response;
use Mock::Mojo::UserAgent;
use Mojo::Date;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojolicious;
use Sentry::DSN;
use Sentry::SDK;
use Sentry::Transport::Http;
use Sentry::Transport::Sender::Mojo;
use Sentry::Transport::State;
use Sentry::Envelope;
use Time::HiRes;

sub sentry_url ($dsn) {
  return Sentry::Transport::Http->new(dsn => Sentry::DSN->parse($dsn))
    ->_sentry_url;
}

sub transport_with ($http) {
  my $transport = Sentry::Transport::Http->new(
    dsn => Sentry::DSN->parse('https://key@sentry.example.com/1'));
  $transport->sender->_http($http);
  return $transport;
}

sub send_event ($transport, $event) {
  return $transport->send_envelope(
    Sentry::Envelope->for_event($event, $transport->dsn));
}

sub response (%attributes) {
  my $headers  = delete $attributes{headers} // {};
  my $response = Mock::Mojo::Response->new(
    is_error => ($attributes{code} // 200) >= 400,
    %attributes
  );
  $response->headers->from_hash($headers);
  return $response;
}

sub transaction () {
  return { type => 'transaction', transaction => '/' };
}

sub sent_types ($http) {
  return [map { $_->{envelope}{items}[0]{header}{type} } $http->requests->@*];
}

# Runs the callbacks on consecutive ticks of the event loop
sub on_ticks (@callbacks) {
  my @result;
  my $tick;
  $tick = sub {
    my $cb = shift @callbacks;
    @result = $cb->();
    return Mojo::IOLoop->next_tick($tick) if @callbacks;
    undef $tick;
    Mojo::IOLoop->stop;
  };
  Mojo::IOLoop->next_tick($tick);
  Mojo::IOLoop->start;
  return @result;
}

# Runs $cb in an event loop the transport has seen iterating
sub in_loop ($cb) {
  return on_ticks(
    sub { Sentry::Transport::Sender::Mojo::_send_in_background() }, $cb);
}

sub sent_in_background ($http) {
  return [map { $_->{background} } $http->requests->@*];
}

describe 'Sentry::Transport::Http' => sub {
  my $http;
  my $transport;

  before each => sub {
    Sentry::Transport::Sender::Mojo->reset_process_state;
    Sentry::Transport::State->reset_all;
    $http      = Mock::Mojo::UserAgent->new;
    $transport = transport_with($http);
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

  describe 'send_envelope()' => sub {
    it 'sends events as envelopes' => sub {
      $http->next_response(response(json => { id => 'x' }));

      my @result
        = send_event($transport, { event_id => 'abc', message => 'hi' });
      my $request = $http->requests->[0];
      delete $request->{envelope}{header}{sent_at};

      my $client = 'sentry.perl/' . Sentry::SDK->VERSION;
      is_deeply [\@result, $request],
        [
          [],
          {
            url     => 'https://sentry.example.com/api/1/envelope/',
            headers => {
              'Content-Type'  => 'application/x-sentry-envelope',
              'User-Agent'    => $client,
              'X-Sentry-Auth' =>
              "Sentry sentry_version=7, sentry_client=$client, sentry_key=key",
            },
            envelope => {
              header =>
              { event_id => 'abc', dsn => 'https://key@sentry.example.com/1', },
              items => [{
                header  => { type     => 'event', length  => 33 },
                payload => { event_id => 'abc',   message => 'hi' },
              }],
            },
            body       => { event_id => 'abc', message => 'hi' },
            background => !!0,
          }
        ];
    };

    it 'sends transactions as envelopes' => sub {
      send_event($transport, transaction());

      is_deeply sent_types($http), ['transaction'];
    };

    it 'suspends sending after a failure' => sub {
      $http->next_response(response(code => 503));
      my $stderr = capture_stderr {
        send_event($transport, {});
        send_event($transport, {});
      };

      is_deeply [scalar $http->requests->@*,
        $stderr =~ /503, suspending/ ? 1 : 0],
        [1, 1];
    };

    it 'suspends sending as long as the rate limit says' => sub {
      $http->next_response(
        response(code => 429, headers => { 'Retry-After' => 3600 }));

      my $stderr = capture_stderr {
        send_event($transport, {});
        send_event($transport, transaction());
      };

      is_deeply [sent_types($http), $stderr =~ /Rate limited/ ? 1 : 0],
        [['event'], 1];
    };

    it 'reads Retry-After as HTTP-date' => sub {
      $http->next_response(response(
        code    => 429,
        headers => { 'Retry-After' => Mojo::Date->new(time + 3600) }
      ));

      send_event($transport, {});
      send_event($transport, {});

      is_deeply sent_types($http), ['event'];
    };

    it 'does not let a limit on transactions block errors' => sub {
      $http->next_response(response(
        code    => 429,
        headers => { 'X-Sentry-Rate-Limits' => '3600:transaction:org' }
      ));
      send_event($transport, transaction());
      $http->next_response(response());

      send_event($transport, transaction());
      send_event($transport, {});

      is_deeply sent_types($http), ['transaction', 'event'];
    };

    it 'applies rate limits of successful responses' => sub {
      $http->next_response(
        response(headers => { 'X-Sentry-Rate-Limits' => '3600:error:key' }));
      send_event($transport, {});
      send_event($transport, {});
      send_event($transport, transaction());

      is_deeply sent_types($http), ['event', 'transaction'];
    };

    it 'shares the suspension between transports' => sub {
      $http->next_response(response(code => undef));
      my $stderr = capture_stderr { send_event($transport, {}) };
      like $stderr, qr/no response, suspending/;

      my $other_http = Mock::Mojo::UserAgent->new;
      send_event(transport_with($other_http), {});

      is scalar $other_http->requests->@*, 0;
    };
  };

  describe 'in a running event loop' => sub {
    before each => sub {
      $http->defer(1);
    };

    after each => sub {
      $http->respond;
    };

    it 'sends in the background' => sub {
      in_loop(sub { send_event($transport, {}) });

      is_deeply sent_in_background($http), [!!1];
    };

    it 'sends synchronously until the loop iterated in this process' => sub {
      on_ticks(
        sub { send_event($transport, {}) },
        sub { send_event($transport, {}) }
      );

      is_deeply sent_in_background($http), [!!0, !!1];
    };

    it 'counts parallel failures once' => sub {
      $http->next_response(response(code => 503));
      my $stderr = capture_stderr {
        in_loop(sub { send_event($transport, {}) for 1 .. 10 });
        $http->respond;
      };
      like $stderr, qr/Error: 503/;

      # A second failure doubles the delay of the first
      is $transport->_state->backoff->failure(Time::HiRes::time + 2), 4;
    };

    it 'drops events beyond 30 pending requests' => sub {
      my $stderr = capture_stderr {
        in_loop(sub { send_event($transport, {}) for 1 .. 31 });
      };

      is_deeply [
        scalar $http->requests->@*,
        $stderr =~ /Too many envelopes pending/ ? 1 : 0
        ],
        [30, 1];
    };

    describe 'after a fork' => sub {
      it 'starts with fresh pending requests and suspensions' => sub {
        in_loop(sub { send_event($transport, {}) for 1 .. 30 });
        $http->next_response(response(code => 503));
        send_event($transport, {});
        my $requests_in_parent = $http->requests->@*;

        local $$ = $$ + 1;
        my $started = Time::HiRes::time;
        my $flushed = Sentry::Transport::Sender::Mojo->flush(5);
        my $waited  = Time::HiRes::time - $started;
        $http->next_response(response());
        send_event($transport, {});
        in_loop(sub { send_event($transport, {}) });

        is_deeply [
          $requests_in_parent, $flushed,
          $waited < 1,
          [map { $_->{background} } $http->requests->@[31 .. 32]]
          ],
          [31, 1, 1, [!!0, !!1]];
      };

      it 'sends synchronously inside the event loop of the parent' => sub {
        in_loop(sub {
          send_event($transport, {});
          local $$ = $$ + 1;
          send_event($transport, {});
        });

        is_deeply sent_in_background($http), [!!1, !!0];
      };

      it 'sends in the background once its own loop iterated' => sub {
        in_loop(sub { send_event($transport, {}) });
        local $$ = $$ + 1;
        on_ticks(
          sub { send_event($transport, {}) },
          sub { send_event($transport, {}) }
        );

        is_deeply sent_in_background($http), [!!1, !!0, !!1];
      };

      it 'ignores responses to requests of the parent' => sub {
        in_loop(sub { send_event($transport, {}) });
        local $$ = $$ + 1;
        $http->next_response(response(code => 503));
        $http->respond;
        send_event($transport, {});

        is scalar $http->requests->@*, 2;
      };
    };
  };

  describe 'flush()' => sub {
    it 'waits for pending events' => sub {
      my @received;
      my $app = Mojolicious->new;
      $app->log->level('fatal');
      $app->routes->post(
        '/api/1/envelope' => sub ($c) {
          push @received,
            Mock::Mojo::UserAgent::parse_envelope($c->req->body)
            ->{items}[0]{payload};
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

      my ($result)
        = in_loop(sub { send_event($transport, { message => 'in loop' }) });
      my $received_before_flush = scalar @received;

      my $flushed = Sentry::Transport::Sender::Mojo->flush(5);

      is_deeply [$result, $received_before_flush, $flushed, \@received],
        [undef, 0, 1, [{ message => 'in loop' }]];
    };

    it 'gives up after the timeout' => sub {
      $http->defer(1);
      in_loop(sub { send_event($transport, {}) });

      my $started = Time::HiRes::time;
      my $flushed = Sentry::Transport::Sender::Mojo->flush(0.2);
      my $waited  = Time::HiRes::time - $started;
      $http->respond;

      is_deeply [$flushed, $waited >= 0.2 && $waited < 1], [!!0, 1];
    };
  };
};

runtests;
