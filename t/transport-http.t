use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Mock::Sentry::Sender;
use POSIX ();
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::SDK;
use Sentry::Transport::Http;
use Sentry::Transport::State;
use Time::HiRes;

sub sentry_url ($dsn) {
  return Sentry::Transport::Http->new(dsn => Sentry::DSN->parse($dsn))
    ->_sentry_url;
}

sub transport_with ($http) {
  return Sentry::Transport::Http->new(
    dsn          => Sentry::DSN->parse('https://key@sentry.example.com/1'),
    _sender      => $http,
    _loop_sender => $http,
  );
}

sub send_event ($transport, $event) {
  return $transport->send_envelope(
    Sentry::Envelope->for_event($event, $transport->dsn));
}

sub response (%attributes) {
  return Mock::Sentry::Sender::response(%attributes);
}

sub transaction () {
  return { type => 'transaction', transaction => '/' };
}

sub sent_types ($http) {
  return [map { $_->{envelope}{items}[0]{header}{type} } $http->requests->@*];
}

describe 'Sentry::Transport::Http' => sub {
  my $http;
  my $transport;

  before each => sub {
    Sentry::Transport::State->reset_all;
    $http      = Mock::Sentry::Sender->new;
    $transport = transport_with($http);
  };

  it 'takes proxies and certificates from the options' => sub {
    my $connection = Sentry::Transport::Http->from_options({
      dsn         => 'https://key@sentry.example.com/1',
      http_proxy  => '',
      https_proxy => 'http://proxy.example.com:3128',
      ca_certs    => '/ca.pem',
    })->_connection;

    is_deeply [map { $connection->$_ }
        qw(url http_proxy https_proxy ca_certs proxy)],
      [
        'https://sentry.example.com/api/1', '',
        'http://proxy.example.com:3128',    '/ca.pem',
        'http://proxy.example.com:3128'
      ];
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
      $http->next_response(response());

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
            background => 0,
          }
        ];
    };

    it 'sends transactions as envelopes' => sub {
      send_event($transport, transaction());

      is_deeply sent_types($http), ['transaction'];
    };

    it 'suspends sending after a failure' => sub {
      $http->next_response(response(status => 503));
      my $stderr = capture_stderr {
        send_event($transport, {});
        send_event($transport, {});
      };

      is_deeply [scalar $http->requests->@*,
        $stderr =~ /503, suspending/ ? 1 : 0],
        [1, 1];
    };

    it 'suspends sending as long as the rate limit says' => sub {
      $http->next_response(response(status => 429, retry_after => 3600));

      my $stderr = capture_stderr {
        send_event($transport, {});
        send_event($transport, transaction());
      };

      is_deeply [sent_types($http), $stderr =~ /Rate limited/ ? 1 : 0],
        [['event'], 1];
    };

    it 'reads Retry-After as HTTP-date' => sub {
      $http->next_response(response(
        status      => 429,
        retry_after =>
          POSIX::strftime('%a, %d %b %Y %H:%M:%S GMT', gmtime(time + 3600))
      ));

      send_event($transport, {});
      send_event($transport, {});

      is_deeply sent_types($http), ['event'];
    };

    it 'does not let a limit on transactions block errors' => sub {
      $http->next_response(response(
        status => 429, rate_limits => '3600:transaction:org'));
      send_event($transport, transaction());
      $http->next_response(response());

      send_event($transport, transaction());
      send_event($transport, {});

      is_deeply sent_types($http), ['transaction', 'event'];
    };

    it 'applies rate limits of successful responses' => sub {
      $http->next_response(response(rate_limits => '3600:error:key'));
      send_event($transport, {});
      send_event($transport, {});
      send_event($transport, transaction());

      is_deeply sent_types($http), ['event', 'transaction'];
    };

    it 'shares the suspension between transports' => sub {
      $http->next_response(Sentry::Transport::Response->new);
      my $stderr = capture_stderr { send_event($transport, {}) };
      like $stderr, qr/no response, suspending/;

      my $other_http = Mock::Sentry::Sender->new;
      send_event(transport_with($other_http), {});

      is scalar $other_http->requests->@*, 0;
    };
  };

  describe 'after a fork' => sub {
    it 'starts with fresh suspensions' => sub {
      $http->next_response(response(status => 503));
      capture_stderr { send_event($transport, {}) };
      local $$ = $$ + 1;
      $http->next_response(response());
      send_event($transport, {});

      is scalar $http->requests->@*, 2;
    };

    it 'ignores responses to requests of the parent' => sub {
      $http->defer(1)->next_response(response(status => 503));
      send_event($transport, {});
      local $$ = $$ + 1;
      my $stderr = capture_stderr { $http->respond };
      $http->defer(0)->next_response(response());
      send_event($transport, {});

      is_deeply [scalar $http->requests->@*, $stderr], [2, ''];
    };
  };

  describe 'with a loop sender' => sub {
    before each => sub {
      $http->in_loop(1)->defer(1);
    };

    it 'sends with it while it is usable' => sub {
      send_event($transport, {});
      $http->in_loop(0);
      send_event($transport, {});
      $http->respond;

      is_deeply [map { $_->{background} } $http->requests->@*], [1, 0];
    };

    it 'counts parallel failures once' => sub {
      $http->next_response(response(status => 503));
      my $stderr = capture_stderr {
        send_event($transport, {}) for 1 .. 10;
        $http->respond;
      };
      like $stderr, qr/Error: 503/;

      # A second failure doubles the delay of the first
      is $transport->_state->backoff->failure(Time::HiRes::time + 2), 4;
    };

    it 'drops what it rejects' => sub {
      my $loop_sender = Mock::Sentry::Sender->new(in_loop => 1);
      no warnings 'redefine';
      local *Mock::Sentry::Sender::send = sub ($self, @requests) {@requests};
      my $stderr = capture_stderr {
        send_event(transport_with($loop_sender), { event_id => 'abc' });
      };

      is_deeply [
        $stderr =~ /Too many envelopes pending, dropping event abc/ ? 1 : 0,
        $transport->client_reports->discarded_events
        ],
        [
          1,
          [{ reason => 'queue_overflow', category => 'error', quantity => 1 }]
        ];
    };

    it 'falls back to the blocking sender if it fails' => sub {
      my $loop_sender = Mock::Sentry::Sender->new(in_loop => 1);
      my $sender      = Mock::Sentry::Sender->new;
      my $transport   = Sentry::Transport::Http->new(
        dsn          => Sentry::DSN->parse('https://key@sentry.example.com/1'),
        _sender      => $sender,
        _loop_sender => $loop_sender,
      );
      no warnings 'redefine';
      my $send = \&Mock::Sentry::Sender::send;
      local *Mock::Sentry::Sender::send = sub ($self, @requests) {
        die "boom\n" if $self == $loop_sender;
        return $self->$send(@requests);
      };

      send_event($transport, {}) for 1 .. 2;

      is_deeply [
        $loop_sender->in_loop,
        scalar $loop_sender->requests->@*,
        scalar $sender->requests->@*
        ],
        [0, 0, 2];
    };

    it 'falls back to the blocking sender if asking it fails' => sub {
      my $loop_sender = Mock::Sentry::Sender->new(in_loop => 1);
      my $sender      = Mock::Sentry::Sender->new;
      my $transport   = Sentry::Transport::Http->new(
        dsn          => Sentry::DSN->parse('https://key@sentry.example.com/1'),
        _sender      => $sender,
        _loop_sender => $loop_sender,
      );
      no warnings 'redefine';
      local *Mock::Sentry::Sender::is_usable = sub ($self) {
        die "boom\n" if $self->in_loop;
        return 0;
      };

      send_event($transport, {});

      is_deeply [
        $loop_sender->in_loop,
        scalar $loop_sender->requests->@*,
        scalar $sender->requests->@*
        ],
        [0, 0, 1];
    };
  };
};

runtests;
