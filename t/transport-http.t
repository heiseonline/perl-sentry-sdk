use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Mock::Sentry::Sender;
use POSIX ();
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::Logger qw(logger);
use Sentry::SDK;
use Sentry::Transport::Http;
use Sentry::Transport::Response;
use Sentry::Transport::Queue;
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

sub network_error () {
  return Sentry::Transport::Response->new(error => 'refused');
}

sub transaction () {
  return { type => 'transaction', transaction => '/' };
}

sub sent_as ($message, %options) {
  my $sender = Mock::Sentry::Sender->new;
  send_event(
    Sentry::Transport::Http->new(
      dsn          => Sentry::DSN->parse('https://key@sentry.example.com/1'),
      _sender      => $sender,
      _loop_sender => $sender,
      %options,
    ),
    { message => $message }
  );
  my $request = $sender->requests->[0];
  return [
    $request->{headers}{'Content-Encoding'},
    substr($request->{raw}, 0, 2),
    $request->{body}{message} eq $message
  ];
}

sub sent_types ($http) {
  return [map { $_->{envelope}{items}[0]{header}{type} } $http->requests->@*];
}

describe 'Sentry::Transport::Http' => sub {
  my $http;
  my $transport;

  before each => sub {
    Sentry::Transport::State->reset_all;
    Sentry::Transport::Queue->reset_all;

    # Repeated warnings are only printed once a minute
    logger->_last_reported({});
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

  it 'limits blocking requests to http_timeout' => sub {
    is_deeply [
      map { Sentry::Transport::Http->from_options($_)->_sender->timeout }
        { dsn => 'https://key@sentry.example.com/1' },
      { dsn => 'https://key@sentry.example.com/1', http_timeout => 0.5 }
      ],
      [2, 0.5];
  };

  it 'takes the transport options' => sub {
    my $transport = Sentry::Transport::Http->from_options({
      dsn                         => 'https://key@sentry.example.com/1',
      http_timeout                => 0.5,
      transport_compression_level => 1,
      send_client_reports         => 0,
      transport_queue_size        => 3,
    });

    is_deeply [
      map { $transport->$_ }
        qw(http_timeout transport_compression_level send_client_reports
        transport_queue_size)
      ],
      [0.5, 1, 0, 3];
  };

  describe '_sentry_url' => sub {
    it 'builds the API URL' => sub {
      is sentry_url('https://key@sentry.example.com/42'),
        'https://sentry.example.com/api/42';
    };

    it 'keeps the path prefix of the DSN' => sub {
      is_deeply [
        map { sentry_url("https://key\@example.com:9000/sentry/42$_") } '',
        '/'
        ],
        [('https://example.com:9000/sentry/api/42') x 2];
    };

    # Not api/0: init rejects such a DSN, a transport made without init
    # must not send elsewhere
    it 'dies without project id' => sub {
      eval { sentry_url('https://key@example.com/sentry') };
      like $@, qr/\ADSN without project id/;
    };
  };

  describe 'send_envelope()' => sub {
    it 'sends events as envelopes' => sub {
      $http->next_response(response());

      my @result
        = send_event($transport, { event_id => 'abc', message => 'hi' });
      my $request = $http->requests->[0];
      delete $request->{envelope}{header}{sent_at};
      delete $request->{raw};
      delete $request->{deadline};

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

    it 'compresses only envelopes of 30 KB or more' => sub {
      my $large = 'x' x (30 * 1024);

      is_deeply [
        sent_as($large), sent_as('hi'),
        sent_as($large, transport_compression_level => 0),
        ],
        [["gzip", "\x1f\x8b", !!1], [undef, '{"', !!1], [undef, '{"', !!1]];
    };

    it 'sends transactions as envelopes' => sub {
      send_event($transport, transaction());

      is_deeply sent_types($http), ['transaction'];
    };

    it 'reports server errors without suspending sending' => sub {
      $http->next_response(response(status => 503));
      my $stderr = capture_stderr {
        send_event($transport, {});
        send_event($transport, {});
      };

      is_deeply [
        scalar $http->requests->@*,
        !!($stderr =~ /Sentry rejected envelope: 503/),
        $transport->client_reports->discarded_events
        ],
        [
          2, !!1,
          [{ reason => 'send_error', category => 'error', quantity => 2 }]
        ];
    };

    it 'tolerates a single network error' => sub {
      $http->next_response(network_error());
      my $stderr = capture_stderr { send_event($transport, {}) };
      $http->next_response(response());
      send_event($transport, {});

      is_deeply [
        scalar $http->requests->@*,
        !!($stderr =~ /Sending envelope failed: refused\n\z/)
        ],
        [2, !!1];
    };

    it 'drops events after repeated network errors and counts them' => sub {
      $http->next_response(network_error());
      my $stderr = capture_stderr {
        send_event($transport, {});
        send_event($transport, {});
        send_event($transport, transaction());
      };

      is_deeply [
        scalar $http->requests->@*,
        !!($stderr =~ /failed: refused, dropping events for 2s/),
        $transport->client_reports->discarded_events
        ],
        [
          2,
          !!1,
          [
            { reason => 'network_error', category => 'error', quantity => 2 },
            { reason => 'network_error', category => 'span',  quantity => 1 },
            {
              reason   => 'network_error',
              category => 'transaction',
              quantity => 1
            },
          ]
        ];
    };

    it 'does not suspend sending for requests cut short by flush' => sub {
      $http->next_response(network_error());
      capture_stderr {
        $transport->send_now(Sentry::Envelope->for_event({}, $transport->dsn),
          Time::HiRes::time - 1)
          for 1 .. 2;
      };
      $http->next_response(response());
      send_event($transport, {});

      is scalar $http->requests->@*, 3;
    };

    it 'suspends sending as long as the rate limit says' => sub {
      $http->next_response(response(status => 429, retry_after => 3600));

      my $stderr = capture_stderr {
        send_event($transport, {});
        send_event($transport, transaction());
      };

      is_deeply [sent_types($http), !!($stderr =~ /Rate limited/)],
        [['event'], !!1];
    };

    it 'reads Retry-After as HTTP-date' => sub {
      $http->next_response(response(
        status      => 429,
        retry_after =>
          POSIX::strftime('%a, %d %b %Y %H:%M:%S GMT', gmtime(time + 3600))
      ));

      capture_stderr {
        send_event($transport, {});
        send_event($transport, {});
      };

      is_deeply sent_types($http), ['event'];
    };

    it 'does not let a limit on transactions block errors' => sub {
      $http->next_response(response(
        status => 429, rate_limits => '3600:transaction:org'));
      capture_stderr { send_event($transport, transaction()) };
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

    it 'applies rate limits to sessions and check-ins' => sub {
      $http->next_response(response(
        rate_limits => '3600:session;monitor:key'));
      send_event($transport, {});
      $transport->send_envelope(Sentry::Envelope->for_items(
        $transport->dsn,
        undef,
        map { Sentry::Envelope::Item->new(type => $_, payload => {}) }
          qw(session sessions check_in)
      ));
      send_event($transport, {});

      is_deeply [sent_types($http),
        $transport->client_reports->discarded_events],
        [
          ['event', 'event'],
          [
            {
              reason   => 'ratelimit_backoff',
              category => 'monitor',
              quantity => 1
            },
            {
              reason   => 'ratelimit_backoff',
              category => 'session',
              quantity => 2
            },
          ]
        ];
    };

    it 'drops attachments with a rate limited event only' => sub {
      $http->next_response(response(rate_limits => '3600:error:key'));
      send_event($transport, {});
      my $attachment = Sentry::Envelope::Item->new(
        type    => 'attachment',
        headers => { filename => 'a.txt' },
        payload => '{}'                       # the mock server parses JSON
      );
      $transport->send_envelope(
        Sentry::Envelope->for_event({}, $transport->dsn, undef, $attachment));
      $transport->send_envelope(Sentry::Envelope->new->add_item($attachment));

      is_deeply [sent_types($http),
        $transport->client_reports->discarded_events],
        [
          ['event', 'attachment'],
          [
            {
              reason   => 'ratelimit_backoff',
              category => 'attachment',
              quantity => 2
            },
            {
              reason   => 'ratelimit_backoff',
              category => 'error',
              quantity => 1
            },
          ]
        ];
    };

    it 'shares the suspension between transports' => sub {
      $http->next_response(network_error());
      my $stderr = capture_stderr { send_event($transport, {}) for 1 .. 2 };
      like $stderr, qr/dropping events for 2s/;

      my $other_http = Mock::Sentry::Sender->new;
      send_event(transport_with($other_http), {});

      is scalar $other_http->requests->@*, 0;
    };
  };

  describe 'client reports' => sub {
    my $items = sub () {
      return [
        map {
          [map { $_->{header}{type} } $_->{envelope}{items}->@*]
        } $http->requests->@*
      ];
    };
    my $report = sub ($request_index) {
      my ($item)
        = grep { $_->{header}{type} eq 'client_report' }
        $http->requests->[$request_index]{envelope}{items}->@*;
      return [
        delete $item->{payload}{timestamp} ? 'timestamp' : (),
        $item->{payload}
      ];
    };

    before each => sub {
      $transport->record_lost_event(sample_rate => 'error', 2);
    };

    it 'travel with the next envelope at most every 30 seconds' => sub {
      send_event($transport, {});
      $transport->_state->reported_at(Time::HiRes::time - 31);
      send_event($transport, {});
      send_event($transport, {});

      is_deeply [$items->(), $report->(1),
        $transport->client_reports->is_empty],
        [
          [['event'], ['event', 'client_report'], ['event']],
          [
            'timestamp',
            {
              discarded_events =>
              [{ reason => 'sample_rate', category => 'error', quantity => 2 }]
            }
          ],
          1
        ];
    };

    it 'are sent on their own by flush, also while rate limited' => sub {
      $http->next_response(response(rate_limits => '60::organization'));
      send_event($transport, {});
      $transport->flush;
      $transport->flush;

      is_deeply [$items->(), $report->(1)->[1]{discarded_events}],
        [
          [['event'], ['client_report']],
          [{ reason => 'sample_rate', category => 'error', quantity => 2 }]
        ];
    };

    it 'are kept if sending them fails' => sub {
      $http->next_response(network_error());
      capture_stderr { $transport->flush };

      is_deeply [$items->(), $transport->client_reports->discarded_events],
        [
          [['client_report']],
          [{ reason => 'sample_rate', category => 'error', quantity => 2 }]
        ];
    };

    it 'are kept if Sentry rejects the envelope' => sub {
      $http->next_response(response(status => 413));
      capture_stderr { $transport->flush };

      is_deeply [$items->(), $transport->client_reports->discarded_events],
        [
          [['client_report']],
          [{ reason => 'sample_rate', category => 'error', quantity => 2 }]
        ];
    };

    it 'are not sent with send_client_reports off' => sub {
      $transport->send_client_reports(0);
      $transport->_state->reported_at(0);
      send_event($transport, {});
      $transport->flush;

      is_deeply $items->(), [['event']];
    };
  };

  describe 'while a request holds sending' => sub {
    my $sent = sub () { scalar $http->requests->@* };

    it 'sends what it held back once released' => sub {
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, {}) for 1 .. 2;
      my $before = $sent->();
      $hold->release;
      $hold->release;

      is_deeply [$before, $sent->(), Sentry::Transport::Queue->size],
        [0, 2, 0];
    };

    it 'sends once the last of nested holds is released' => sub {
      my $outer = Sentry::Transport::Queue->hold;
      my $inner = Sentry::Transport::Queue->hold;
      send_event($transport, {});
      $inner->release;
      my $before = $sent->();
      $outer->release;

      is_deeply [$before, $sent->()], [0, 1];
    };

    it 'releases a hold that goes out of scope' => sub {
      {
        my $hold = Sentry::Transport::Queue->hold;
        send_event($transport, {});
      }

      is $sent->(), 1;
    };

    it 'sends in the background right away' => sub {
      $http->in_loop(1);
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, {});

      is $sent->(), 1;
    };

    it 'drops envelopes beyond transport_queue_size and counts them' => sub {
      $transport->transport_queue_size(2);
      my $hold   = Sentry::Transport::Queue->hold;
      my $stderr = capture_stderr { send_event($transport, {}) for 1 .. 3 };
      $hold->release;

      is_deeply [
        $sent->(),
        !!($stderr =~ /Too many envelopes held back, dropping envelope/),
        $transport->client_reports->discarded_events
        ],
        [
          2,
          !!1,
          [{ reason => 'queue_overflow', category => 'error', quantity => 1 }]
        ];
    };

    it 'spends at most http_timeout on release, flush sends the rest' => sub {
      my $now = 1_000;
      no warnings 'redefine';
      local *Time::HiRes::time = sub () {$now};
      $http->clock(\$now);
      $transport->http_timeout(0.2);
      $http->delay(0.15);
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, {}) for 1 .. 3;
      $hold->release;
      my $on_release = $sent->();
      my $flushed    = $transport->flush(1);

      is_deeply [$on_release, $sent->(), $flushed], [2, 3, 1];
    };

    # The error page of a request that died waits for it
    it 'ends every request within http_timeout before the response' => sub {
      my $now = 1_000;
      no warnings 'redefine';
      local *Time::HiRes::time = sub () {$now};
      $http->clock(\$now);
      $transport->http_timeout(0.2);
      $http->delay(0.15);
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, {}) for 1 .. 3;
      $hold->release(before_response => 1);

      is_deeply [
        [map { $_->{deadline} } $http->requests->@*],
        Sentry::Transport::Queue->size
        ],
        [[1_000.2, 1_000.2], 1];
    };

    it 'sends held errors before held transactions' => sub {
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, $_) for transaction(), {}, transaction(), {};
      $hold->release;

      is_deeply sent_types($http), [qw(event event transaction transaction)];
    };

    it 'drains the queue on flush also without DSN' => sub {
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, {});

      is_deeply [Sentry::Transport::Http->new->flush(1), $sent->()], [1, 1];
    };

    it 'lets flush limit every request by its timeout' => sub {
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, {});
      no warnings 'redefine';
      local *Time::HiRes::time = sub () {1_000};
      $transport->flush(1);

      is $http->requests->[0]{deadline}, 1_001;
    };

    it 'leaves held envelopes of the parent to the parent' => sub {
      my $hold = Sentry::Transport::Queue->hold;
      send_event($transport, {});
      {
        local $$ = $$ + 1;
        $transport->flush(1);
        $hold->release;
      }
      my $in_child = $sent->();
      $hold->release;

      is_deeply [$in_child, $sent->()], [0, 0];
    };
  };

  describe 'is_healthy()' => sub {
    it 'is false while Sentry rate-limits transactions' => sub {
      my $healthy = $transport->is_healthy;
      $http->next_response(
        response(rate_limits => '60:transaction:organization'));
      send_event($transport, {});
      my $now = Time::HiRes::time;

      is_deeply [
        $healthy, $transport->is_healthy($now),
        $transport->is_healthy($now + 61)
        ],
        [!!1, !!0, !!1];
    };

    # Sentry still takes traces
    it 'is true while Sentry rate-limits only other categories' => sub {
      $http->next_response(
        response(rate_limits => '60:log;error:organization'));
      send_event($transport, {});

      ok $transport->is_healthy;
    };

    it 'is false while sending is suspended after network errors' => sub {
      $http->next_response(network_error());
      my @healthy;
      capture_stderr {
        push @healthy,
          map { send_event($transport, {}); $transport->is_healthy } 1 .. 2;
      };

      is_deeply [@healthy, $transport->is_healthy(Time::HiRes::time + 3)],
        [!!1, !!0, !!1];
    };
  };

  describe 'after a fork' => sub {
    it 'keeps the rate limits of the parent' => sub {
      $http->next_response(response(status => 429, retry_after => 3600));
      capture_stderr { send_event($transport, {}) };
      local $$ = $$ + 1;
      send_event($transport, {});

      is_deeply [
        scalar $http->requests->@*,
        $transport->client_reports->discarded_events
        ],
        [
          1,
          [{
            reason   => 'ratelimit_backoff',
            category => 'error',
            quantity => 1
          }]
        ];
    };

    it 'keeps the network backoff of the parent' => sub {
      $http->next_response(network_error());
      capture_stderr { send_event($transport, {}) for 1 .. 2 };
      local $$ = $$ + 1;
      $http->next_response(response());
      capture_stderr { send_event($transport, {}) };

      is_deeply [
        scalar $http->requests->@*,
        $transport->client_reports->discarded_events
        ],
        [2,
          [{ reason => 'network_error', category => 'error', quantity => 1 }]];
    };

    it 'ignores responses to requests of the parent' => sub {
      $http->defer(1)->next_response(network_error());
      send_event($transport, {}) for 1 .. 2;
      local $$ = $$ + 1;
      my $stderr = capture_stderr { $http->respond };
      $http->defer(0)->next_response(response());
      send_event($transport, {});

      is_deeply [scalar $http->requests->@*, $stderr], [3, ''];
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

      is_deeply [map { $_->{background} } $http->requests->@*], [!!1, !!0];
    };

    it 'goes on sending after network errors in the background' => sub {
      $http->next_response(network_error());
      my $stderr = capture_stderr {
        send_event($transport, {}) for 1 .. 3;
        $http->respond;
      };
      $http->in_loop(0)->defer(0)->next_response(response());
      send_event($transport, {});

      is_deeply [
        scalar $http->requests->@*,
        [$stderr =~ /(dropping events)/g],
        $transport->client_reports->discarded_events
        ],
        [
          4, [],
          [{ reason => 'network_error', category => 'error', quantity => 3 }]
        ];
    };

    it 'drops what it rejects' => sub {
      my $loop_sender = Mock::Sentry::Sender->new(in_loop => 1);
      no warnings 'redefine';
      local *Mock::Sentry::Sender::send = sub ($self, @requests) {@requests};
      my $stderr = capture_stderr {
        send_event(transport_with($loop_sender), { event_id => 'abc' });
      };

      is_deeply [
        !!($stderr =~ /Too many envelopes pending, dropping event abc/),
        $transport->client_reports->discarded_events
        ],
        [
          !!1,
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
