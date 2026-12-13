use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::SenderProcess qw(describe_sender_process kill_sender sender);
use Local::Wait qw(wait_until);
use POSIX ();
use Sentry::Internal::Client::Cores ();
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::Instrumentation::Web::Request;
use Sentry::Internal::Event;
use Sentry::Internal::ItemType;
use Sentry::Internal::Runtime;
use Sentry::Internal::TransactionSource;
use Sentry::SDK;
use Sentry::Test::Server;

# Spec: telemetry/logs/#buffering. A worker hands the logs of each request
# over to its sender process as the request ends, which batches them: what
# it holds goes with every flush, close or exit of the client, to the
# client's Sentry only, and only once.
describe_sender_process sub {
  my sub init($sentry, %options) {
    Sentry::SDK->init({
      dsn => $sentry->dsn,
      send_client_reports => 0,
      auto_session_tracking => 0,
      batch_flush_interval => 30,
      %options,
    });
    return;
  }

  # A request of the worker logging @bodies
  my sub request(@bodies) {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = Sentry::Instrumentation::Web::Request->begin(
        name => 'GET /',
        source => Sentry::Internal::TransactionSource::URL,
      );
      Sentry::SDK->logger->info($_) for @bodies;
      $request->finish(200);
    });
    return;
  }

  # The bodies of each log envelope Sentry got, or the names of each
  # metrics envelope
  my sub batches($sentry, $type = 'log', $field = 'body') {
    return [
      map { [map { $_->{$field} } $_->payload->{items}->@*] }
        grep { $_->type eq $type }
        map { $_->items->@* }
        $sentry->envelopes->@*,
    ];
  }

  # What the client reports Sentry got counted as lost, of $category
  my sub lost($sentry, $category) {
    return [
      grep { $_->{category} eq $category }
        map { $_->payload->{discarded_events}->@* }
        grep { $_->type eq 'client_report' }
        map { $_->items->@* }
        $sentry->envelopes->@*,
    ];
  }

  before each => sub {
    Sentry::Internal::Runtime->serves_requests(
      Sentry::Internal::Runtime::FASTCGI,
    );
  };

  it 'sends what the sender batched and the client buffered at a flush' => sub {
    my $sentry = Sentry::Test::Server->start;
    init($sentry);
    request('handed over');
    Sentry::SDK->logger->info('buffered');
    Sentry::SDK->metrics->count('handed.over');
    request();
    Sentry::SDK->metrics->count('buffered');
    my $before = [
      map { batches($sentry, @$_) } ['log'], ['trace_metric', 'name'],
    ];
    Sentry::SDK->flush(5);

    is_deeply
      [$before, batches($sentry), batches($sentry, 'trace_metric', 'name')],
      [[[], []], [['handed over', 'buffered']], [['handed.over', 'buffered']]];
  };

  it 'sends them when the client closes' => sub {
    my $sentry = Sentry::Test::Server->start;
    init($sentry);
    request('handed over');
    Sentry::SDK->logger->info('buffered');
    Sentry::SDK->close(5);

    is_deeply batches($sentry), [['handed over', 'buffered']];
  };

  # The old client is closed: its batch went to its Sentry, nothing waits
  # to come late, nothing of it goes to the new one
  it 'sends them to the old Sentry when initialized again' => sub {
    my ($old, $new) = map { Sentry::Test::Server->start } 1, 2;
    init($old);
    request('old');
    init($new);
    my $right_away = batches($old);
    request('new');
    Sentry::SDK->close(5);

    is_deeply [$right_away, batches($old), batches($new)],
      [[['old']], [['old']], [['new']]];
  };

  # A child starts with a sender of its own and without what its parent
  # buffered, which the parent sends
  it 'keeps the batches of a forked child and its parent apart' => sub {
    my $sentry = Sentry::Test::Server->start;
    init($sentry);
    request('parent before');
    my $pid = fork // die "fork: $!";
    if (!$pid) {
      request('child');
      Sentry::SDK->close(5);
      POSIX::_exit(0);
    }
    waitpid $pid, 0;
    my $from_child = batches($sentry);
    request('parent after');
    Sentry::SDK->flush(5);

    is_deeply [$from_child, batches($sentry)],
      [[['child']], [['child'], ['parent before', 'parent after']]];
  };

  # Not sent: counted, as the envelope was done only once they are sent
  it 'counts the logs a killed sender process held as lost' => sub {
    my $sentry = Sentry::Test::Server->start;
    init($sentry, send_client_reports => 1, transport_queue_size => 1);
    request('held');

    # Healthy once its queue of one is empty: the sender took the envelope
    my $sender = sender();
    wait_until(sub { $sender->is_healthy }, 5);
    my $stderr = stderr_of {
      kill_sender($sender);
      Sentry::SDK->flush(5);
    };

    is_deeply
      [
        batches($sentry),
        [$stderr =~ /WARNING: (.+)/g],
        lost($sentry, 'log_item'),
      ],
      [
        [],
        [
          'The sender process ended (it ended)',
          'Dropping envelope: the sender process lost it',
        ],
        [
          {
            reason => 'internal_sdk_error',
            category => 'log_item',
            quantity => 1,
          },
        ],
      ];
  };

  # What else came with the logs was sent at once
  it 'counts only the logs as lost, of an envelope with more' => sub {
    my $sentry = Sentry::Test::Server->start;
    init($sentry, send_client_reports => 1, transport_queue_size => 1);
    my $envelope = Sentry::Envelope->new;
    $envelope->add_item(
      Sentry::Envelope::Item->for_batch(Sentry::Internal::ItemType::LOG, [
        { body => 'held' },
      ]),
    );
    $envelope->add_item(
      Sentry::Internal::Event->from_hash({
        message => 'sent',
      })->to_envelope_item,
    );
    Sentry::Internal::Client::Cores->current->transport->send_envelope(
      $envelope,
    );

    my $sender = sender();
    wait_until(sub { $sender->is_healthy && $sentry->events->@* }, 5);
    stderr_of {
      kill_sender($sender);
      Sentry::SDK->flush(5);
    };

    is_deeply
      [
        [map { $_->{message} } $sentry->events->@*],

        # Bytes as the client counts them
        [
          map {
            [
              $_->@{qw(category reason)},
              $_->{category} eq 'log_byte' || $_->{quantity},
            ]
          }
            sort { $a->{category} cmp $b->{category} }
            map { $_->payload->{discarded_events}->@* }
            grep { $_->type eq 'client_report' }
            map { $_->items->@* }
            $sentry->envelopes->@*,
        ],
      ],
      [
        ['sent'],
        [
          ['log_byte', 'internal_sdk_error', !!1],
          ['log_item', 'internal_sdk_error', 1],
        ],
      ];
  };

  # Sending goes on after the flush gave up, which must not send again
  it 'sends a batch once when a flush runs out of time' => sub {
    my $sentry = Sentry::Test::Server->start;
    init($sentry, http_timeout => 5);
    request('slow');
    $sentry->hold;
    my $flushed = Sentry::SDK->flush(0.5);
    $sentry->release;
    $sentry->wait_until(sub { batches($sentry)->@* });
    Sentry::SDK->close(5);

    is_deeply [$flushed, batches($sentry)], [!!0, [['slow']]];
  };

  # Spec: foundations/transport/rate-limiting, applied as late as possible
  it 'drops a batch of logs while they are rate limited, counted' => sub {
    my $sentry = Sentry::Test::Server->start;

    # Also of the sender process it starts
    my $stderr = stderr_of {
      init($sentry, send_client_reports => 1);
      $sentry->respond_with(status => 429, headers => {
        'X-Sentry-Rate-Limits' => '60:log_item:organization',
      });
      Sentry::SDK->capture_message('limited');
      Sentry::SDK->flush(5);
      $sentry->respond_with;
      request('limited');
      Sentry::SDK->flush(5);
      request();
      Sentry::SDK->close(5);
    };

    is_deeply
      [
        batches($sentry),
        [$stderr =~ /WARNING: (Rate limited) \(/g],
        lost($sentry, 'log_item'),
      ],
      [
        [],
        ['Rate limited'],
        [
          {
            reason => 'ratelimit_backoff',
            category => 'log_item',
            quantity => 1,
          },
        ],
      ];
  };
};

runtests;
