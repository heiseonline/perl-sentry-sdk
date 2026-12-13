use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Fork qw(in_child);
use Local::HttpServer;
use Local::Match qw(anything is_matching);
use Local::Mock qw(spy stub wrap);
use Mock::Sentry::Delivery;
use POSIX ();
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Internal::Event;
use Sentry::Envelope::Item;
use Sentry::Internal::Logger qw(logger);
use Sentry::SDK;
use Sentry::Test::Clock;
use Sentry::Options;
use Sentry::Transport::Http;
use Sentry::Internal::Transport::Response;
use Sentry::Internal::DataCategory;
use Sentry::Internal::ItemType;
use Sentry::Internal::Transport::ClientReports qw(BEFORE_SEND SAMPLE_RATE);
use Sentry::Internal::Transport::Queue;
use Sentry::Internal::Transport::State;
use Sentry::Internal::JSON qw(encode_json);
use Sentry::Internal::Clock ();
use Sentry::Internal::Process ();

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# Runs $code with the system's monotonic clock, which deadlines go by, at
# the time $now refers to, as is the rest of the example
sub with_system_clock($now, $code) {
  stub('Sentry::Internal::Clock', 'system_monotonic', sub () { $$now });
  return $code->();
}

sub sentry_url($dsn) {
  return Sentry::Transport::Http->new(dsn => Sentry::DSN->parse($dsn)->value)
    ->delivery
    ->connection
    ->url;
}

# What the process knows about $transport's Sentry
sub state_of($transport) {
  return Sentry::Internal::Transport::State->for_dsn($transport->dsn);
}

# The failures in a row its backoff counts
sub failures($transport) {
  return state_of($transport)->backoff->failures;
}

sub transport_with($http, %options) {
  return Sentry::Transport::Http->new(
    dsn => Sentry::DSN->parse('https://key@sentry.example.com/1')->value,
    delivery => $http,
    loop_delivery => $http->loop,
    %options,
  );
}

sub send_event($transport, $event) {
  return $transport->send_envelope(
    Sentry::Internal::Event->from_hash($event)->to_envelope($transport->dsn),
  );
}

# The discards recorded, whether still pending or reported already in what
# $http sent
sub discarded($transport, $http) {
  my $reports = Sentry::Internal::Transport::ClientReports->new;
  $reports->record(
    $_->{reason},
    Sentry::Internal::DataCategory->parse($_->{category}),
    $_->{quantity},
  ) for
    (
      map { $_->{payload}{discarded_events}->@* }
        grep { $_->{header}{type} eq 'client_report' }
        map { $_->{envelope}{items}->@* }
        $http->requests->@*
    ),
    $transport->client_reports->discarded_events->@*;
  return $reports->discarded_events;
}

sub response(%attributes) {
  return Mock::Sentry::Delivery::response(%attributes);
}

sub network_error() {
  return Sentry::Internal::Transport::Response->new(error => 'refused');
}

sub send_span($transport) {
  return $transport->send_envelope(
    Sentry::Envelope->for_items(
      $transport->dsn,
      undef,
      Sentry::Envelope::Item->for_spans([{ name => '/' }]),
    ),
  );
}

sub sent_as($message, %options) {
  my $sender = Mock::Sentry::Delivery->new;
  send_event(
    Sentry::Transport::Http->new(
      dsn => Sentry::DSN->parse('https://key@sentry.example.com/1')->value,
      delivery => $sender,
      loop_delivery => $sender->loop,
      %options,
    ),
    { message => $message },
  );
  my $request = $sender->requests->[0];
  return [
    $request->{headers}{'Content-Encoding'},
    substr($request->{raw}, 0, 2),
    $request->{body}{message} eq $message,
  ];
}

sub log_batch($count) {
  return { items => [map { { body => "log $_" } } 1 .. $count] };
}

# An envelope of $count logs
sub send_logs($transport, $count) {
  return $transport->send_envelope(
    Sentry::Envelope->for_items(
      $transport->dsn,
      undef,
      Sentry::Envelope::Item->for_batch(
        Sentry::Internal::ItemType::LOG,
        log_batch($count)->{items},
      ),
    ),
  );
}

sub sent_types($http) {
  return [map { $_->{envelope}{items}[0]{header}{type} } $http->requests->@*];
}

describe 'Sentry::Transport::Http' => sub {
  my $http;
  my $transport;

  before each => sub {
    # Also the logger: repeated warnings are only printed once a minute
    Sentry::Internal::Process->reset_for_tests;
    $http = Mock::Sentry::Delivery->new;
    $transport = transport_with($http);
  };

  it 'takes proxies and certificates from the options' => sub {
    my $connection = Sentry::Transport::Http->from_options(
      Sentry::Options->new({
        dsn => 'https://key@sentry.example.com/1',
        http_proxy => '',
        https_proxy => 'http://proxy.example.com:3128',
        ca_certs => __FILE__,
      }),
    )->delivery->connection;

    is_deeply
      [map { $connection->$_ } qw(url http_proxy https_proxy ca_certs proxy)],
      [
        'https://sentry.example.com/api/1',
        '',
        'http://proxy.example.com:3128',
        __FILE__,
        'http://proxy.example.com:3128',
      ];
  };

  it 'limits blocking requests to http_timeout' => sub {
    is_deeply
      [
        map {
          Sentry::Transport::Http->from_options(
            Sentry::Options->new($_),
          )->delivery->timeout
        } { dsn => 'https://key@sentry.example.com/1' },
          { dsn => 'https://key@sentry.example.com/1', http_timeout => 0.5 },
      ],
      [2, 0.5];
  };

  it 'takes the transport options' => sub {
    my $transport = Sentry::Transport::Http->from_options(
      Sentry::Options->new({
        dsn => 'https://key@sentry.example.com/1',
        http_timeout => 0.5,
        transport_compression_level => 1,
        send_client_reports => 0,
        transport_queue_size => 3,
      }),
    );

    is_deeply
      [
        map { $transport->$_ } qw(
          http_timeout transport_compression_level send_client_reports
          transport_queue_size
        ),
      ],
      [0.5, 1, !!0, 3];
  };

  it 'has the defaults of the options' => sub {
    my $transport = Sentry::Transport::Http->new;
    my @names = qw(
      http_timeout transport_compression_level send_client_reports
      transport_queue_size shutdown_timeout batch_flush_interval
    );

    is_deeply { map { ($_ => $transport->$_) } @names },
      {
        http_timeout => 2,
        transport_compression_level => 6,
        send_client_reports => !!1,
        transport_queue_size => 100,
        shutdown_timeout => 2,
        batch_flush_interval => 5,
      };
  };

  describe '_sentry_url' => sub {
    it 'builds the API URL' => sub {
      is sentry_url('https://key@sentry.example.com/42'),
        'https://sentry.example.com/api/42';
    };

    it 'keeps the path prefix of the DSN' => sub {
      is_deeply
        [
          map { sentry_url("https://key\@example.com:9000/sentry/42$_") }
            '',
            '/',
        ],
        [('https://example.com:9000/sentry/api/42') x 2];
    };
  };

  describe 'send_envelope()' => sub {
    it 'sends events as envelopes' => sub {
      my $clock = Sentry::Test::Clock->freeze(EPOCH);
      $http->next_response(response());

      my @result = send_event($transport, {
        event_id => 'abc',
        message => 'hi',
      });
      my $request = $http->requests->[0];
      delete $request->{raw};

      my $client = 'sentry.perl/' . Sentry::SDK->VERSION;
      is_deeply [\@result, $request],
        [
          [],
          {
            url => 'https://sentry.example.com/api/1/envelope/',
            headers => {
              'Content-Type' => 'application/x-sentry-envelope',
              'User-Agent' => $client,
              'X-Sentry-Auth' => "Sentry sentry_version=7, sentry_client=$client, sentry_key=key",
            },
            envelope => {
              header => {
                event_id => 'abc',
                dsn => 'https://key@sentry.example.com/1',
                sent_at => Sentry::Internal::Clock::rfc3339(EPOCH),
              },
              items => [
                {
                  header => { type => 'event', length => 33 },
                  payload => { event_id => 'abc', message => 'hi' },
                },
              ],
            },
            body => { event_id => 'abc', message => 'hi' },
            seconds_left => undef,
            background => !!0,
          },
        ];
    };

    it 'compresses only envelopes of 30 KB or more' => sub {
      my $large = 'x' x (30 * 1024);

      is_deeply
        [
          sent_as($large),
          sent_as('hi'),
          sent_as($large, transport_compression_level => 0),
        ],
        [['gzip', "\x1f\x8b", !!1], [undef, '{"', !!1], [undef, '{"', !!1]];
    };

    it 'sends spans as envelopes' => sub {
      send_span($transport);

      is_deeply sent_types($http), ['span'];
    };

    it 'reports server errors without suspending sending' => sub {
      $http->next_response(response(status => 503));
      my $stderr = stderr_of {
        send_event($transport, {});
        send_event($transport, {});
      };

      is_deeply
        [
          scalar $http->requests->@*,
          !!($stderr =~ /Sentry rejected envelope: 503/),
          $transport->client_reports->discarded_events,
        ],
        [
          2,
          !!1,
          [{ reason => 'send_error', category => 'error', quantity => 2 }],
        ];
    };

    # client-reports.mdx, network-413
    it 'names the size limit when Sentry rejects an envelope as too large' => sub {
      $http->next_response(response(status => 413));
      my $stderr = stderr_of { send_event($transport, { event_id => 'abc' }) };

      is_deeply [$stderr, $transport->client_reports->discarded_events],
        [
          '[Sentry::Transport::Protocol] ERROR: Sentry rejected event abc:' .
            " 413, larger than its size limit\n",
          [{ reason => 'send_error', category => 'error', quantity => 1 }],
        ];
    };

    it 'tolerates a single network error' => sub {
      $http->next_response(network_error());
      my $stderr = stderr_of { send_event($transport, {}) };
      $http->next_response(response());
      send_event($transport, {});

      is_deeply
        [
          scalar $http->requests->@*,
          !!($stderr =~ /Sending envelope failed: refused\n\z/),
        ],
        [2, !!1];
    };

    it 'drops events after repeated network errors and counts them' => sub {
      $http->next_response(network_error());
      my $stderr = stderr_of {
        send_event($transport, {});
        send_event($transport, {});
        send_span($transport);
      };

      is_deeply
        [
          scalar $http->requests->@*,
          !!($stderr =~ /failed: refused, dropping events for 2s/),
          $transport->client_reports->discarded_events,
        ],
        [
          2,
          !!1,
          [
            { reason => 'network_error', category => 'error', quantity => 2 },
            { reason => 'network_error', category => 'span', quantity => 1 },
          ],
        ];
    };

    # E.g. a missing IO::Socket::SSL: nothing Sentry or the network did
    it 'counts failures of the SDK as such, without suspending sending' => sub {
      $http->next_response(
        Sentry::Internal::Transport::Response->new(
          error => "Size of response body exceeds the maximum allowed of 65536\n",
          sdk_error => !!1,
        ),
      );
      my $stderr = stderr_of { send_event($transport, {}) for 1 .. 3; };

      is_deeply
        [
          scalar $http->requests->@*,
          $stderr,
          $transport->client_reports->discarded_events,
          failures($transport),
        ],
        [
          3,
          '',
          [
            {
              reason => 'internal_sdk_error',
              category => 'error',
              quantity => 3,
            },
          ],
          0,
        ];
    };

    # Every envelope fails alike, which the client reports alone would hide
    it 'warns about a broken configuration once per process' => sub {
      $http->next_response(
        Sentry::Internal::Transport::Response->new(
          error => "IO::Socket::SSL 1.42 must be installed for https support\n",
          sdk_error => !!1,
          misconfigured => !!1,
        ),
      );
      # While debugging, the logger prints every repetition: not its
      # repetition limit keeps the warning quiet. The next example's
      # reset_for_tests drops this logger.
      logger->set_debug(1);
      my $warnings = sub ($stderr) { join '', $stderr =~ /^.*WARNING.*\n/mg };
      my $stderr = join '',
        map { $warnings->(stderr_of { send_event($transport, {}) }) } 1 .. 2;
      my $in_child = in_child(sub {
        $warnings->(stderr_of { send_event($transport, {}) });
      });

      my $warning =
        '[Sentry::Transport::Protocol] WARNING: Cannot send to Sentry:' .
        " IO::Socket::SSL 1.42 must be installed for https support\n";
      is_deeply
        [$stderr, $in_child, $transport->client_reports->discarded_events],
        [
          $warning,
          $warning,
          [
            {
              reason => 'internal_sdk_error',
              category => 'error',
              quantity => 2,
            },
          ],
        ];
    };

    it 'logs failures of the SDK with debug' => sub {
      $http->next_response(
        Sentry::Internal::Transport::Response->new(
          error => "Wide character in request message body\n",
          sdk_error => !!1,
        ),
      );
      my $logged = spy('Sentry::Internal::Logger', 'log');
      send_event($transport, {});

      is_matching [grep { $_->[1] =~ /failed in the SDK/ } $logged->calls->@*],
        [
          [
            anything(),
            'Sending envelope failed in the SDK: Wide character in request message body',
            'Sentry::Internal::Transport::Protocol',
          ],
        ];
    };

    it 'does not suspend sending for requests cut short by flush' => sub {
      my $now = 0;
      $http->clock(\$now);
      $http->delay(1);
      $http->next_response(network_error());
      with_system_clock(\$now, sub {
        stderr_of {
          $transport->sending_by(0.5, sub { send_event($transport, {}) })
            for 1 .. 2;
        };
        $http->next_response(response());
        send_event($transport, {});
      });

      is scalar $http->requests->@*, 3;
    };

    it 'suspends sending as long as the rate limit says' => sub {
      $http->next_response(response(status => 429, retry_after => 3600));

      my $stderr = stderr_of {
        send_event($transport, {});
        send_span($transport);
      };

      is_deeply [sent_types($http), !!($stderr =~ /Rate limited/)],
        [['event'], !!1];
    };

    it 'reads Retry-After as HTTP-date' => sub {
      $http->next_response(
        response(
          status => 429,
          retry_after => POSIX::strftime(
            '%a, %d %b %Y %H:%M:%S GMT',
            gmtime(time + 3600),
          ),
        ),
      );

      stderr_of {
        send_event($transport, {});
        send_event($transport, {});
      };

      is_deeply sent_types($http), ['event'];
    };

    it 'does not let a limit on spans block errors' => sub {
      $http->next_response(
        response(status => 429, rate_limits => '3600:span:org'),
      );
      stderr_of { send_span($transport) };
      $http->next_response(response());

      send_span($transport);
      send_event($transport, {});

      is_deeply sent_types($http), ['span', 'event'];
    };

    it 'applies rate limits of successful responses' => sub {
      $http->next_response(response(rate_limits => '3600:error:key'));
      send_event($transport, {});
      send_event($transport, {});
      send_span($transport);

      is_deeply sent_types($http), ['event', 'span'];
    };

    it 'applies rate limits to sessions and check-ins' => sub {
      $http->next_response(response(rate_limits => '3600:session;monitor:key'));
      send_event($transport, {});
      $transport->send_envelope(
        Sentry::Envelope->for_items(
          $transport->dsn,
          undef,
          map { Sentry::Envelope::Item->new(type => $_, payload => {}) }
            Sentry::Internal::ItemType::SESSION,
            Sentry::Internal::ItemType::SESSIONS,
            Sentry::Internal::ItemType::CHECK_IN,
        ),
      );
      send_event($transport, {});

      is_deeply [sent_types($http), discarded($transport, $http)],
        [
          ['event', 'event'],
          [
            {
              reason => 'ratelimit_backoff',
              category => 'monitor',
              quantity => 1,
            },
            {
              reason => 'ratelimit_backoff',
              category => 'session',
              quantity => 2,
            },
          ],
        ];
    };

    it 'drops attachments with a rate limited event only' => sub {
      $http->next_response(response(rate_limits => '3600:error:key'));
      send_event($transport, {});
      my $attachment = Sentry::Envelope::Item->new(
        type => Sentry::Internal::ItemType::ATTACHMENT,
        headers => { filename => 'a.txt' },
        payload => '{}', # the mock server parses JSON
      );
      $transport->send_envelope(
        Sentry::Internal::Event->from_hash({})->to_envelope(
          $transport->dsn,
          undef,
          $attachment,
        ),
      );
      $transport->send_envelope(Sentry::Envelope->new->add_item($attachment));

      is_deeply [sent_types($http), discarded($transport, $http)],
        [
          ['event', 'attachment'],
          [
            {
              reason => 'ratelimit_backoff',
              category => 'attachment',
              quantity => 2,
            },
            {
              reason => 'ratelimit_backoff',
              category => 'error',
              quantity => 1,
            },
          ],
        ];
    };

    it 'shares the suspension between transports' => sub {
      $http->next_response(network_error());
      my $stderr = stderr_of { send_event($transport, {}) for 1 .. 2 };
      like $stderr, qr/dropping events for 2s/;

      my $other_http = Mock::Sentry::Delivery->new;
      send_event(transport_with($other_http), {});

      is scalar $other_http->requests->@*, 0;
    };

    # rate-limiting.mdx: "Rate limits must be tracked per each DSN"
    it 'keeps rate limits and discards of another key apart' => sub {
      $http->next_response(response(status => 429));
      stderr_of { send_event($transport, {}) };
      $transport->record_lost_event(
        SAMPLE_RATE,
        Sentry::Internal::DataCategory::ERROR,
      );

      my $other_http = Mock::Sentry::Delivery->new;
      my $other = Sentry::Transport::Http->new(
        dsn => Sentry::DSN->parse('https://other@sentry.example.com/1')->value,
        delivery => $other_http,
        loop_delivery => $other_http->loop,
      );
      send_event($other, {});

      is_deeply
        [
          scalar $other_http->requests->@*,
          $other->client_reports->discarded_events,
          $transport->client_reports->discarded_events,
        ],
        [
          1,
          [],
          [{ reason => 'sample_rate', category => 'error', quantity => 1 }],
        ];
    };
  };

  describe 'retrying' => sub {
    # Per request, the seconds its attempts may take where the application
    # waits, where it does not, and its own deadline
    my $retry_deadlines = sub () {
      my @left;
      wrap('Mock::Sentry::Delivery', 'send', sub ($send, $delivery, $request) {
        my $deadline = $request->deadline;
        push @left, [
          (map { $request->retry->deadline($_)->remaining } !!1, !!0),
          $deadline && $deadline->remaining,
        ];
        return $send->($delivery, $request);
      });
      return \@left;
    };

    it 'gives each request retries within http_timeout or 30 seconds, and ' .
      'its deadline' => sub {
      my $now = 0;
      my $left = $retry_deadlines->();
      my $transport = transport_with($http, http_timeout => 0.5);
      with_system_clock(\$now, sub {
        send_event($transport, {});
        $transport->sending_by(0.2, sub { send_event($transport, {}) });
      });

      is_deeply $left, [[0.5, 30, undef], [0.5, 30, 0.2]];
    };

    describe 'with HTTP::Tiny' => sub {
      my $pauses;

      before each => sub {
        stub('Sentry::Internal::Random', 'random', sub () { 0.5 });
        $pauses = stub(
          'Sentry::Internal::Transport::Delivery::HttpTiny',
          'pause_before_retry',
          sub (@) {},
        );
      };

      my $transport_for = sub ($server) {
        return Sentry::Transport::Http->new(
          dsn => Sentry::DSN->parse(
            'http://key@127.0.0.1:' . $server->port . '/1',
          )->value,
        );
      };

      it 'sends an envelope again whose connection closed, losing nothing' => sub {
        my $server = Local::HttpServer->start('', Local::HttpServer->ok);
        my $transport = $transport_for->($server);

        send_event($transport, { message => 'retried' });

        is_deeply
          [
            scalar $server->requests->@*,
            scalar $pauses->calls->@*,
            $transport->client_reports->discarded_events,
            failures($transport),
          ],
          [2, 1, [], 0];
      };

      # Sent in the application's process, e.g. by a flush in its error
      # handling
      it "leaves the application's \$@ alone" => sub {
        my $server = Local::HttpServer->start('', '');
        my $transport = $transport_for->($server);

        my $errsv;
        stderr_of {
          local $@ = "the application's error\n";
          send_event($transport, {});
          $errsv = $@;
        };

        is $errsv, "the application's error\n";
      };

      # Where the application waits, once only
      it 'counts an envelope lost once all attempts failed, as one failure' => sub {
        my $server = Local::HttpServer->start('', '');
        my $transport = $transport_for->($server);

        my $stderr = stderr_of { send_event($transport, {}) };

        is_deeply
          [
            scalar $server->requests->@*,
            [map { $_->[1] } $pauses->calls->@*],
            !!($stderr =~
              /\A\[Sentry::Transport::Protocol\] WARNING: Sending envelope failed: Unexpected end of stream[^\n]*\n\z/),
            $transport->client_reports->discarded_events,
            failures($transport),
          ],
          [
            2,
            [0.2],
            !!1,
            [{ reason => 'network_error', category => 'error', quantity => 1 }],
            1,
          ];
      };

      # In the sender process: an envelope outlives an outage of half a
      # minute. Only its loss counts.
      it 'backs off for 30 seconds where the application does not wait' => sub {
        my $server = Local::HttpServer->start(('') x 10);
        my $transport = $transport_for->($server);
        $transport->delivery->waited(!!0);
        my $now = 0;
        $pauses = stub(
          'Sentry::Internal::Transport::Delivery::HttpTiny',
          'pause_before_retry',
          sub ($delivery, $seconds) {
            $now += $seconds;
            undef;
          },
        );

        with_system_clock(\$now, sub {
          stderr_of { send_event($transport, {}) };
        });

        is_deeply
          [
            [map { $_->[1] } $pauses->calls->@*],
            scalar $server->requests->@*,
            $transport->client_reports->discarded_events,
            failures($transport),
          ],
          [
            [0.2, 0.4, 0.8, 1.6, 3.2, 6.4, 12.8],
            8,
            [{ reason => 'network_error', category => 'error', quantity => 1 }],
            1,
          ];
      };
    };
  };

  describe 'client reports' => sub {
    my $items = sub () {
      return [
        map {
          [map { $_->{header}{type} } $_->{envelope}{items}->@*]
        } $http->requests->@*,
      ];
    };
    my $report = sub ($request_index) {
      my ($item) = grep {
        $_->{header}{type} eq 'client_report'
      } $http->requests->[$request_index]{envelope}{items}->@*;
      return $item->{payload};
    };
    my $clock;

    before each => sub {
      $clock = Sentry::Test::Clock->freeze(EPOCH);
      $transport->record_lost_event(
        SAMPLE_RATE,
        Sentry::Internal::DataCategory::ERROR,
        2,
      );
    };

    after each => sub { $clock->unfreeze };

    # client-reports.mdx, SDK recommendations: attached to envelopes sent
    # anyway, so that a short-lived process (CGI) sends no envelope of
    # its own for them
    it 'travel with the next envelope, then at most every 30 seconds' => sub {
      send_event($transport, {});
      $transport->record_lost_event(
        BEFORE_SEND,
        Sentry::Internal::DataCategory::ERROR,
      );
      send_event($transport, {});
      $clock->advance(30);
      send_event($transport, {});

      is_deeply
        [
          $items->(),
          $report->(0),
          $report->(2),
          $transport->client_reports->is_empty,
        ],
        [
          [['event', 'client_report'], ['event'], ['event', 'client_report']],
          {
            timestamp => EPOCH,
            discarded_events => [
              { reason => 'sample_rate', category => 'error', quantity => 2 },
            ],
          },
          {
            timestamp => EPOCH + 30,
            discarded_events => [
              { reason => 'before_send', category => 'error', quantity => 1 },
            ],
          },
          !!1,
        ];
    };

    # A 429 rejects the envelope: Sentry counts the items it limited, not
    # the discards the report in it carried
    it 'are kept if Sentry rate limits the envelope they travel in' => sub {
      $http->next_response(response(status => 429, retry_after => 60));
      stderr_of { send_event($transport, {}) };

      is_deeply [$items->(), $transport->client_reports->discarded_events],
        [
          [['event', 'client_report']],
          [{ reason => 'sample_rate', category => 'error', quantity => 2 }],
        ];
    };

    # Setting the system's time back must not hold them back for that long
    it 'go by the monotonic clock, with timestamps of the wall clock' => sub {
      send_event($transport, {});
      $transport->record_lost_event(
        SAMPLE_RATE,
        Sentry::Internal::DataCategory::ERROR,
        2,
      );
      $clock->set_wall_clock(EPOCH - 3600)->advance(30);
      send_event($transport, {});

      is_deeply [$items->(), $report->(1)],
        [
          [['event', 'client_report'], ['event', 'client_report']],
          {
            timestamp => EPOCH - 3600 + 30,
            discarded_events => [
              { reason => 'sample_rate', category => 'error', quantity => 2 },
            ],
          },
        ];
    };

    it 'are sent on their own by flush, also while rate limited' => sub {
      $http->next_response(response(rate_limits => '60::organization'));
      send_event($transport, {});
      $transport->record_lost_event(
        BEFORE_SEND,
        Sentry::Internal::DataCategory::ERROR,
      );
      $transport->flush;
      $transport->flush;

      is_deeply [$items->(), $report->(1)->{discarded_events}],
        [
          [['event', 'client_report'], ['client_report']],
          [{ reason => 'before_send', category => 'error', quantity => 1 }],
        ];
    };

    it 'are kept if sending them fails' => sub {
      $http->next_response(network_error());
      stderr_of { $transport->flush };

      is_deeply [$items->(), $transport->client_reports->discarded_events],
        [
          [['client_report']],
          [{ reason => 'sample_rate', category => 'error', quantity => 2 }],
        ];
    };

    it 'are kept if Sentry rejects the envelope' => sub {
      $http->next_response(response(status => 413));
      stderr_of { $transport->flush };

      is_deeply [$items->(), $transport->client_reports->discarded_events],
        [
          [['client_report']],
          [{ reason => 'sample_rate', category => 'error', quantity => 2 }],
        ];
    };

    # client-reports.mdx, aggregation: a no-op without client reports
    # Sentry's state is the DSN's: with them on, those of the group, too
    it 'are not even recorded with send_client_reports off' => sub {
      my @discarded = map {
        my $transport = transport_with($http, send_client_reports => $_);
        $transport->record_lost_event(
          BEFORE_SEND,
          Sentry::Internal::DataCategory::ERROR,
        );
        $http->next_response(network_error());
        stderr_of { send_event($transport, {}) };
        $transport->client_reports->discarded_events;
      } 1, 0;

      is_deeply \@discarded, [
        [
          { reason => 'before_send', category => 'error', quantity => 1 },
          { reason => 'network_error', category => 'error', quantity => 1 },
          { reason => 'sample_rate', category => 'error', quantity => 2 },
        ],
        [],
      ];
    };

    it 'are not sent with send_client_reports off' => sub {
      my $transport = transport_with($http, send_client_reports => 0);
      state_of($transport)->reported_at(0); # reports are due
      send_event($transport, {});
      $transport->flush;

      is_deeply $items->(), [['event']];
    };
  };

  # client-reports.mdx, processing failures: the envelope is
  # discarded as internal_sdk_error
  describe 'when sending dies in the SDK' => sub {
    before each => sub {
      stub('Sentry::Envelope', 'serialize', sub (@) { die "broken\n" });
    };

    it 'counts the envelope lost' => sub {
      my $stderr = stderr_of { send_event($transport, {}) };

      is_deeply
        [
          !!($stderr =~ /ERROR: Sending envelope failed in the SDK: broken/),
          $transport->client_reports->discarded_events,
        ],
        [
          !!1,
          [
            {
              reason => 'internal_sdk_error',
              category => 'error',
              quantity => 1,
            },
          ],
        ];
    };

    it 'counts the envelope lost that a request held back' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {});
      stderr_of { $hold->release };

      is_deeply
        [
          Sentry::Internal::Transport::Queue->size,
          $transport->client_reports->discarded_events,
        ],
        [
          0,
          [
            {
              reason => 'internal_sdk_error',
              category => 'error',
              quantity => 1,
            },
          ],
        ];
    };
  };

  describe 'while a request holds sending' => sub {
    my $sent = sub () { scalar $http->requests->@* };

    it 'sends what it held back once released' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {}) for 1 .. 2;
      my $before = $sent->();
      $hold->release;
      $hold->release;

      is_deeply [$before, $sent->(), Sentry::Internal::Transport::Queue->size],
        [0, 2, 0];
    };

    it 'sends once the last of nested holds is released' => sub {
      my $outer = Sentry::Internal::Transport::Queue->hold;
      my $inner = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {});
      $inner->release;
      my $before = $sent->();
      $outer->release;

      is_deeply [$before, $sent->()], [0, 1];
    };

    it 'releases a hold that goes out of scope' => sub {
      {
        my $hold = Sentry::Internal::Transport::Queue->hold;
        send_event($transport, {});
      }

      is $sent->(), 1;
    };

    it 'sends in the background right away' => sub {
      $http->in_loop(1);
      my $hold = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {});

      is $sent->(), 1;
    };

    # logs.mdx, buffering: "a hard limit of 1000 queued log events", with
    # the up to 99 the client buffers
    it 'holds back 900 logs at most' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      my $stderr = stderr_of { send_logs($transport, 400) for 1 .. 3 };
      $hold->release;

      is_deeply
        [
          $sent->(),
          [$stderr =~ /(Too many logs held back, dropping envelope)/g],
          discarded($transport, $http),
        ],
        [
          2,
          ['Too many logs held back, dropping envelope'],
          [
            {
              reason => 'buffer_overflow',
              category => 'log_byte',
              quantity => length encode_json({
                version => 2,
                log_batch(400)->%*,
              }),
            },
            {
              reason => 'buffer_overflow',
              category => 'log_item',
              quantity => 400,
            },
          ],
        ];
    };

    # Also those pending in the background count, until they are done
    it 'keeps 900 logs pending in the background at most' => sub {
      $http->in_loop(1);
      $http->defer(1);
      my $hold = Sentry::Internal::Transport::Queue->hold;
      my $stderr = stderr_of { send_logs($transport, $_) for 450, 450, 1 };
      my $before = $sent->();
      $http->respond;
      send_logs($transport, 1);

      is_deeply
        [
          $before,
          $sent->(),
          [$stderr =~ /(Too many logs pending, dropping envelope)/g],
          discarded($transport, $http),
        ],
        [
          2,
          3,
          ['Too many logs pending, dropping envelope'],
          [
            {
              reason => 'buffer_overflow',
              category => 'log_byte',
              quantity => length encode_json({
                version => 2,
                log_batch(1)->%*,
              }),
            },
            {
              reason => 'buffer_overflow',
              category => 'log_item',
              quantity => 1,
            },
          ],
        ];
    };

    it 'drops envelopes beyond transport_queue_size and counts them' => sub {
      my $transport = transport_with($http, transport_queue_size => 2);
      my $hold = Sentry::Internal::Transport::Queue->hold;
      my $stderr = stderr_of { send_event($transport, {}) for 1 .. 3 };
      $hold->release;

      is_deeply
        [
          $sent->(),
          !!($stderr =~ /Too many envelopes held back, dropping envelope/),
          discarded($transport, $http),
        ],
        [
          2,
          !!1,
          [{ reason => 'queue_overflow', category => 'error', quantity => 1 }],
        ];
    };

    it 'spends at most http_timeout on release, flush sends the rest' => sub {
      my $now = 1_000;
      $http->clock(\$now);
      my $transport = transport_with($http, http_timeout => 0.2);
      $http->delay(0.15);
      my ($on_release, $flushed) = with_system_clock(\$now, sub {
        my $hold = Sentry::Internal::Transport::Queue->hold;
        send_event($transport, {}) for 1 .. 3;
        $hold->release;
        ($sent->(), $transport->flush(1));
      });

      is_deeply [$on_release, $sent->(), $flushed], [2, 3, !!1];
    };

    # The error page of a request that died waits for it
    it 'ends every request within http_timeout before the response' => sub {
      my $now = 0;
      $http->clock(\$now);
      my $transport = transport_with($http, http_timeout => 0.2);
      $http->delay(0.15);
      with_system_clock(\$now, sub {
        my $hold = Sentry::Internal::Transport::Queue->hold;
        send_event($transport, {}) for 1 .. 3;
        $hold->release(before_response => 1);
      });

      is_deeply
        [
          [map { $_->{seconds_left} } $http->requests->@*],
          Sentry::Internal::Transport::Queue->size,
        ],
        [[0.2, 0.2 - 0.15], 1];
    };

    it 'sends held errors before held spans' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      for (1 .. 2) {
        send_span($transport);
        send_event($transport, {});
      }
      $hold->release;

      is_deeply sent_types($http), [qw(event event span span)];
    };

    # E.g. flush($end - time) in an END block that came late
    it 'takes a flush timeout below 0 as no waiting' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {});

      is_deeply [$transport->flush(-1), $sent->()], [!!0, 0];
    };

    it 'drains the queue on flush also without DSN' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {});

      is_deeply [Sentry::Transport::Http->new->flush(1), $sent->()], [1, 1];
    };

    it 'lets flush limit every request by its timeout' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {});
      my $now = 1_000;
      with_system_clock(\$now, sub { $transport->flush(1) });

      is $http->requests->[0]{seconds_left}, 1;
    };

    it 'leaves held envelopes of the parent to the parent' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      send_event($transport, {});
      my $in_child = in_child(sub {
        $transport->flush(1);
        $hold->release;
        $sent->();
      });
      $hold->release;

      is_deeply [$in_child, $sent->()], [0, 1];
    };
  };

  describe 'is_healthy()' => sub {
    it 'is false while Sentry rate-limits spans' => sub {
      my $clock = Sentry::Test::Clock->freeze(EPOCH);
      my @healthy = ($transport->is_healthy);
      $http->next_response(response(rate_limits => '60:span:organization'));
      send_event($transport, {});
      push @healthy, $transport->is_healthy;
      $clock->advance(60);

      is_deeply [@healthy, $transport->is_healthy], [!!1, !!0, !!1];
    };

    # Sentry still takes traces
    it 'is true while Sentry rate-limits only other categories' => sub {
      $http->next_response(
        response(rate_limits => '60:log;error:organization'),
      );
      send_event($transport, {});

      ok $transport->is_healthy;
    };

    it 'is false while sending is suspended after network errors' => sub {
      my $clock = Sentry::Test::Clock->freeze(EPOCH);
      $http->next_response(network_error());
      my @healthy;
      stderr_of {
        push @healthy,
          map {
            send_event($transport, {});
            $transport->is_healthy;
          } 1 .. 2;
      };
      $clock->advance(2);

      is_deeply [@healthy, $transport->is_healthy], [!!1, !!0, !!1];
    };
  };

  describe 'after a fork' => sub {
    it 'keeps the rate limits of the parent' => sub {
      $http->next_response(response(status => 429, retry_after => 3600));
      stderr_of { send_event($transport, {}) };

      is_deeply
        [
          in_child(sub {
            send_event($transport, {});
            (
              scalar $http->requests->@*,
              $transport->client_reports->discarded_events,
            );
          }),
        ],
        [
          1,
          [
            {
              reason => 'ratelimit_backoff',
              category => 'error',
              quantity => 1,
            },
          ],
        ];
    };

    it 'keeps the network backoff of the parent' => sub {
      $http->next_response(network_error());
      stderr_of { send_event($transport, {}) for 1 .. 2 };

      is_deeply
        [
          in_child(sub {
            $http->next_response(response());
            stderr_of { send_event($transport, {}) };
            (
              scalar $http->requests->@*,
              $transport->client_reports->discarded_events,
            );
          }),
        ],
        [
          2,
          [{ reason => 'network_error', category => 'error', quantity => 1 }],
        ];
    };

    it 'ignores responses to requests of the parent' => sub {
      $http->defer(1)->next_response(network_error());
      send_event($transport, {}) for 1 .. 2;

      is_deeply
        [
          in_child(sub {
            my $stderr = stderr_of { $http->respond };
            $http->defer(0)->next_response(response());
            send_event($transport, {});
            (scalar $http->requests->@*, $stderr);
          }),
        ],
        [3, ''];
    };
  };

  describe 'with a loop delivery' => sub {
    before each => sub { $http->in_loop(1)->defer(1) };

    it 'sends with it while it is usable' => sub {
      send_event($transport, {});
      $http->in_loop(0);
      send_event($transport, {});
      $http->respond;

      is_deeply [map { $_->{background} } $http->requests->@*], [!!1, !!0];
    };

    it 'suspends sending after network errors in the background as well' => sub {
      $http->next_response(network_error());
      my $stderr = stderr_of {
        send_event($transport, {}) for 1 .. 3;
        $http->respond;
        $http->in_loop(0)->defer(0)->next_response(response());
        send_event($transport, {});
      };

      is_deeply
        [
          scalar $http->requests->@*,
          [$stderr =~ /(dropping events for \d+s)/g],
          $transport->client_reports->discarded_events,
        ],
        [
          3,
          ['dropping events for 2s'],
          [{ reason => 'network_error', category => 'error', quantity => 4 }],
        ];
    };

    # A handler blocking the loop lets requests time out as well
    it 'goes on sending after failures that say nothing about Sentry' => sub {
      $http->next_response(
        Sentry::Internal::Transport::Response->new(
          error => 'Request timeout',
          inconclusive => !!1,
        ),
      );
      my $stderr = stderr_of {
        send_event($transport, {}) for 1 .. 3;
        $http->respond;
      };
      $http->in_loop(0)->defer(0)->next_response(response());
      send_event($transport, {});

      is_deeply
        [
          scalar $http->requests->@*,
          [$stderr =~ /(dropping events)/g],
          discarded($transport, $http),
        ],
        [
          4,
          [],
          [{ reason => 'network_error', category => 'error', quantity => 3 }],
        ];
    };

    it 'drops what it rejects' => sub {
      stub('Mock::Sentry::Delivery::Loop', 'send', sub ($self, $request) {
        !!0;
      });
      my $stderr = stderr_of { send_event($transport, { event_id => 'abc' }) };

      is_deeply
        [
          !!($stderr =~ /Too many envelopes pending, dropping event abc/),
          scalar $http->requests->@*,
          $transport->client_reports->discarded_events,
        ],
        [
          !!1,
          0,
          [{ reason => 'queue_overflow', category => 'error', quantity => 1 }],
        ];
    };

    it 'falls back to the blocking delivery if it fails' => sub {
      stub('Mock::Sentry::Delivery::Loop', 'send', sub ($self, $request) {
        $self->mock->in_loop(0);
        return !!0;
      });

      send_event($transport, {}) for 1 .. 2;
      $http->respond;

      is_deeply
        [
          [map { $_->{background} } $http->requests->@*],
          $transport->client_reports->discarded_events,
        ],
        [[!!0, !!0], []];
    };
  };

  # client.mdx, client lifecycle: flush blocks at most its timeout, also
  # for what the client buffered (logs, metrics, spans)
  describe 'Sentry::Client->flush' => sub {
    my ($now, $root);

    before each => sub {
      $now = 0;
      $http->clock(\$now);
      $http->delay(0.15);
      Sentry::SDK->init({
        dsn => 'https://key@sentry.example.com/1',
        transport => $transport,
        traces_sample_rate => 1,
        http_timeout => 2,
      });
      Sentry::SDK->logger->info('buffered');
      Sentry::SDK->metrics->count('buffered', 1);

      # Waits for the rest of its trace
      $root = Sentry::SDK->start_span({ name => 'root' });
      Sentry::SDK->start_span({ name => 'buffered' })->end;
    };

    after each => sub { Sentry::SDK->init({}) };

    it 'sends buffered telemetry by its deadline, the rest waits' => sub {
      my $flushed = with_system_clock(\$now, sub { Sentry::SDK->flush(0.2) });

      is_deeply
        [
          $flushed,
          [map { $_->{seconds_left} } $http->requests->@*],
          Sentry::Internal::Transport::Queue->size,
        ],
        [!!0, [0.2, 0.2 - 0.15], 1];
    };

    # A daemon without requests holding sending may flush rarely
    it 'sends what waited before the next envelope' => sub {
      with_system_clock(\$now, sub { Sentry::SDK->flush(0.2) });
      with_system_clock(\$now, sub { send_event($transport, {}) });

      is_deeply [sent_types($http), Sentry::Internal::Transport::Queue->size],
        [[qw(log trace_metric span event)], 0];
    };

    it 'sends what waited with the next flush' => sub {
      with_system_clock(\$now, sub { Sentry::SDK->flush(0.2) });
      my $flushed = with_system_clock(\$now, sub { Sentry::SDK->flush(1) });

      is_deeply [$flushed, sent_types($http)],
        [!!1, [qw(log trace_metric span)]];
    };
  };
};

runtests;
