use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Fork    qw(in_child);
use Local::Mock    qw(spy stub);
use Mock::Sentry::Delivery;
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::Internal::Deadline;
use Sentry::Internal::ItemType;
use Sentry::Internal::Process ();
use Sentry::Internal::Runtime qw(FASTCGI);
use Sentry::Internal::Transport::Connection;
use Sentry::Internal::Transport::Protocol;
use Sentry::Internal::Transport::Queue;
use Sentry::Internal::Transport::Route::EventLoop;
use Sentry::Internal::Transport::Route::HeldQueue;
use Sentry::Internal::Transport::Route::Inline;
use Sentry::Internal::Transport::Route::SenderProcess;
use Sentry::Internal::Transport::Routes;
use Sentry::Internal::Transport::SenderHost;

# Stands in for a Sentry::Internal::Transport::SenderProcess: takes what it
# is told to, and leaves what it is given to leave
package Local::FakeSenderProcess {
  use Sentry::Internal::Base -base;

  has usable         => (is => 'rw',   default => !!1);
  has takes          => (is => 'rw',   default => !!1);
  has takes_sessions => (is => 'rw',   default => !!1);
  has running        => (is => 'rw',   default => !!0);
  has flushed        => (is => 'rw',   default => !!1);
  has stopped        => (is => 'rw',   default => !!0);
  has healthy        => (is => 'rw',   default => !!1);
  has logs           => (is => 'rw',   default => 0);
  has got            => (is => 'lazy', default => sub { [] });
  has lost           => (is => 'rw',   default => sub { [] });
  has unsent         => (is => 'rw',   default => sub { [] });

  sub is_usable  ($self) { $self->usable }
  sub is_healthy ($self) { $self->healthy }

  sub send ($self, $envelope) {
    push $self->got->@*, ['envelope', $envelope] if $self->takes;
    return $self->takes;
  }

  sub send_sessions ($self, $envelope) {
    push $self->got->@*, ['sessions', $envelope] if $self->takes_sessions;
    return $self->takes_sessions;
  }

  sub is_running ($self) { $self->running }

  sub flush ($self, $deadline) {
    push $self->got->@*, ['flush'];
    return $self->flushed;
  }

  sub stop ($self) {
    $self->stopped(!!1);
    return;
  }

  sub take_lost ($self) {
    my @lost = $self->lost->@*;
    $self->lost([]);
    return @lost;
  }

  sub take_unsent ($self) {
    my @unsent = $self->unsent->@*;
    $self->unsent([]);
    return @unsent;
  }

  sub pump ($self) {
    return !!($self->lost->@* || $self->unsent->@*);
  }

  has detached => (is => 'rw', default => !!0);

  sub detach ($self) {
    $self->detached(!!1);
    return;
  }
}

sub event ($message) {
  return Sentry::Envelope->new->add_item(Sentry::Envelope::Item->new(
    type    => 'event',
    payload => { message => $message }
  ));
}

sub logs ($count) {
  return Sentry::Envelope->new->add_item(
    Sentry::Envelope::Item->for_batch(
      Sentry::Internal::ItemType::LOG,
      [map { { body => "log $_" } } 1 .. $count]
    )
  );
}

sub sessions () {
  return Sentry::Envelope->new->add_item(Sentry::Envelope::Item->new(
    type    => 'sessions',
    payload => { aggregates => [] }
  ));
}

# The routes of a transport whose deliveries are $http, as
# Sentry::Transport::Http makes them
sub routes_with ($http, %options) {
  my $protocol = Sentry::Internal::Transport::Protocol->new(
    dsn => Sentry::DSN->parse('https://key@sentry.example.com/1')->value,
    sentry_client               => 'sentry.perl/0',
    http_timeout                => 5,
    transport_compression_level => 0,
    send_client_reports         => 0,
    deliveries                  => [$http->loop, $http],
  );
  return Sentry::Internal::Transport::Routes->new(
    protocol   => $protocol,
    event_loop => Sentry::Internal::Transport::Route::EventLoop->new(
      protocol => $protocol,
      delivery => $http->loop
    ),
    sender_process => Sentry::Internal::Transport::Route::SenderProcess->new(
      protocol   => $protocol,
      connection =>
        Sentry::Internal::Transport::Connection->new(url => $protocol->url),
      shutdown_timeout     => 2,
      transport_queue_size => 100,
      batch_flush_interval => 5,
      %options,
    ),
    held_queue => Sentry::Internal::Transport::Route::HeldQueue->new(
      protocol   => $protocol,
      queue_size => 2
    ),
    inline =>
      Sentry::Internal::Transport::Route::Inline->new(protocol => $protocol),
  );
}

# How each request went: in the background of the loop, or not, and the
# message it carried
sub requests_of ($http) {
  return [map { [$_->{background} ? 'loop' : 'inline', $_->{body}{message}] }
      $http->requests->@*];
}

# The sender processes SenderHost makes are $process
sub with_sender_process ($process) {
  stub('Sentry::Internal::Transport::SenderProcess', 'new', sub (@) {$process});
  Sentry::Internal::Runtime->serves_requests(FASTCGI);
  return $process;
}

# [reason, message or type] of each envelope recorded as lost
sub lost_of ($calls) {
  return [
    map {
      my (undef, $reason, $envelope) = $_->@*;
      my $item = $envelope->items->[0];
      [
        $reason,
        $item->type eq 'event' ? $item->payload->{message} : $item->type
      ]
    } $calls->calls->@*
  ];
}

describe 'Sentry::Internal::Transport::Routes' => sub {
  my ($http, $routes, $lost);

  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $http   = Mock::Sentry::Delivery->new;
    $routes = routes_with($http);
    $lost   = spy('Sentry::Internal::Transport::Protocol', 'record_lost');
  };

  after each => sub {
    Sentry::Internal::Process->reset_for_tests;
  };

  describe 'send' => sub {
    it 'sends in the background while the loop takes requests' => sub {
      $http->in_loop(1);
      my $hold = Sentry::Internal::Transport::Queue->hold;
      $routes->send(event('in the loop'));

      is_deeply [requests_of($http),
        Sentry::Internal::Transport::Queue->size],
        [[['loop', 'in the loop']], 0];
    };

    it
      'hands envelopes to the sender process rather than holding them back' =>
      sub {
        my $process = with_sender_process(Local::FakeSenderProcess->new);
        my $hold    = Sentry::Internal::Transport::Queue->hold;
        $routes->send(event('handed over'), sessions());

        is_deeply [
          [map { $_->[0] } $process->got->@*], requests_of($http),
          Sentry::Internal::Transport::Queue->size
        ],
        [[qw(envelope sessions)], [], 0];
      };

    it 'holds envelopes back while a request runs' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      $routes->send(event('held'));
      my @before
        = (requests_of($http), Sentry::Internal::Transport::Queue->size);
      $hold->release;

      is_deeply [@before, requests_of($http)], [[], 1, [['inline', 'held']]];
    };

    it 'holds back what it has no time left for' => sub {
      $routes->sending_by(
        Sentry::Internal::Deadline->after(0),
        sub { $routes->send(event('late')) }
      );

      is_deeply [requests_of($http),
        Sentry::Internal::Transport::Queue->size], [[], 1];
    };

    it 'sends what it held back before the next envelope in the background' =>
      sub {
        $routes->sending_by(
          Sentry::Internal::Deadline->after(0),
          sub { $routes->send(event('late')) }
        );
        $http->in_loop(1);
        $routes->send(event('next'));

        is_deeply requests_of($http), [['loop', 'late'], ['loop', 'next']];
      };

    it 'hands over what the sender process takes as session counts only' =>
      sub {
        my $process = with_sender_process(
          Local::FakeSenderProcess->new(takes_sessions => !!0));
        $routes->send(sessions());

        is_deeply [map { $_->[0] } $process->got->@*], ['envelope'];
      };

    it 'sends what it held back before the next envelope' => sub {
      $routes->sending_by(
        Sentry::Internal::Deadline->after(0),
        sub { $routes->send(event('late')) }
      );
      $routes->send(event('next'));

      is_deeply requests_of($http), [['inline', 'late'], ['inline', 'next']];
    };

    it 'drops what the held back queue has no room for' => sub {
      my $hold   = Sentry::Internal::Transport::Queue->hold;
      my $stderr = stderr_of {
        $routes->send(map { event($_) } 1 .. 3)
      };

      is_deeply [
        Sentry::Internal::Transport::Queue->size,
        lost_of($lost),
        [$stderr =~ /(Too many envelopes held back, dropping envelope)/g]
        ],
        [
          2,
          [['queue_overflow', 3]],
          ['Too many envelopes held back, dropping envelope']
        ];
    };

    it 'leaves what the sender process cannot take to the next route' => sub {
      with_sender_process(Local::FakeSenderProcess->new(takes => !!0))
        ->usable(!!0);
      $routes->send(event('declined'));

      is_deeply requests_of($http), [['inline', 'declined']];
    };

    it 'drops what a busy sender process does not take' => sub {
      with_sender_process(Local::FakeSenderProcess->new(takes => !!0));
      my $stderr = stderr_of { $routes->send(event('busy')) };

      is_deeply [
        requests_of($http), lost_of($lost),
        [$stderr =~ /(Sender process busy, dropping envelope)/g]
        ],
        [
          [],
          [['queue_overflow', 'busy']],
          ['Sender process busy, dropping envelope']
        ];
    };

    # logs.mdx, buffering
    for my $case (
      ['sent', sub { }, 'pending'],
      [
        'held back', sub { Sentry::Internal::Transport::Queue->hold },
        'held back'
      ],
      [
        'handed over',
        sub { with_sender_process(Local::FakeSenderProcess->new) },
        'handed over'
      ],
    ) {
      my ($way, $setup, $waiting) = $case->@*;
      it "drops logs beyond those that may wait, $way" => sub {
        my $hold = $setup->();
        stub('Sentry::Internal::Transport::Protocol',
          'pending_logs', sub (@) {850});
        my $stderr = stderr_of { $routes->send(logs(50), logs(51)) };

        is_deeply [
          lost_of($lost),
          [$stderr =~ /(Too many logs \w+(?: \w+)?, dropping envelope)/g]
          ],
          [
            [['buffer_overflow', 'log']],
            ["Too many logs $waiting, dropping envelope"]
          ];
      };
    }

    it 'counts the logs the sender process and the queue keep waiting' =>
      sub {
        my $process
        = with_sender_process(Local::FakeSenderProcess->new(logs => 800));
        my $hold = Sentry::Internal::Transport::Queue->hold;
        $routes->send(event('starts it'));
        $process->usable(!!0);
        Sentry::Internal::Transport::Queue->add($routes, logs(50), 10);
        stderr_of { $routes->send(logs(51)) };

        is_deeply lost_of($lost), [['buffer_overflow', 'log']];
      };
  };

  describe 'settle' => sub {
    it
      'records what the sender process lost and sends what it did not get, past it'
      => sub {
        my $process = with_sender_process(Local::FakeSenderProcess->new(
          lost   => [['internal_sdk_error', event('lost')]],
          unsent => [event('unsent')],
        ));
        stderr_of { $routes->settle($process) };

        is_deeply [lost_of($lost), requests_of($http), $process->got],
        [[['internal_sdk_error', 'lost']], [['inline', 'unsent']], []];
      };

    it 'sends what the sender process did not get in the background' => sub {
      my $process = with_sender_process(
        Local::FakeSenderProcess->new(unsent => [event('unsent')]));
      $http->in_loop(1);
      $routes->settle($process);

      is_deeply requests_of($http), [['loop', 'unsent']];
    };

    it 'holds back what the sender process did not get during a request' =>
      sub {
        my $process = with_sender_process(
          Local::FakeSenderProcess->new(unsent => [event('unsent')]));
        my $hold = Sentry::Internal::Transport::Queue->hold;
        $routes->settle($process);

        is_deeply [requests_of($http),
          Sentry::Internal::Transport::Queue->size], [[], 1];
      };

    it 'settles after each envelope handed over' => sub {
      my $process = with_sender_process(
        Local::FakeSenderProcess->new(unsent => [event('unsent')]));
      $routes->send(event('handed over'));

      is_deeply [requests_of($http), scalar $process->got->@*],
        [[['inline', 'unsent']], 1];
    };
  };

  describe 'send_now' => sub {
    it 'never holds back' => sub {
      my $hold = Sentry::Internal::Transport::Queue->hold;
      $routes->send_now(event('now'));

      is_deeply [requests_of($http),
        Sentry::Internal::Transport::Queue->size], [[['inline', 'now']], 0];
    };

    it 'sends by the earlier of its deadline and the one it sends by' => sub {
      $routes->sending_by(
        Sentry::Internal::Deadline->after(30),
        sub {
          $routes->send_now(event('flush'),
            Sentry::Internal::Deadline->after(60));
          $routes->send_now(event('own'),
            Sentry::Internal::Deadline->after(10));
        }
      );

      is_deeply [map { sprintf '%.0f', $_->{seconds_left} }
          $http->requests->@*], [30, 10];
    };

    # Nobody waits for the loop: only its own deadline binds it
    it 'sends in the background of the loop by its own deadline only' => sub {
      $http->in_loop(1);
      $routes->sending_by(
        Sentry::Internal::Deadline->after(5),
        sub {
          $routes->send_now(event('own'),
            Sentry::Internal::Deadline->after(30));
          $routes->send(event('none'));
        }
      );

      is_deeply [
        requests_of($http),
        [
          map { defined $_ ? sprintf('%.0f', $_) : undef }
          map { $_->{seconds_left} } $http->requests->@*
        ]
        ],
        [[['loop', 'own'], ['loop', 'none']], [30, undef]];
    };
  };

  describe 'flush' => sub {
    it 'sends what it held back, then the client report, then waits' => sub {
      $routes->sending_by(
        Sentry::Internal::Deadline->after(0),
        sub { $routes->send(event('late')) }
      );
      $http->defer(1);
      stub('Sentry::Internal::Transport::Protocol',
        'send_client_report',
        sub ($protocol, $deadline) { $protocol->send(event('report')) });
      my $all_sent = $routes->flush(Sentry::Internal::Deadline->after(5));

      is_deeply [requests_of($http), $all_sent],
        [[['inline', 'late'], ['inline', 'report']], !!0];
    };

    it 'leaves the client report to a running sender process' => sub {
      my $process
        = with_sender_process(Local::FakeSenderProcess->new(running => !!1));
      $routes->send(event('handed over'));
      my $reports = stub('Sentry::Internal::Transport::Protocol',
        'send_client_report', sub (@) { });
      stub(
        'Sentry::Internal::Transport::Protocol',
        'add_client_report',
        sub ($protocol, $envelope, @) {
          $envelope->add_item(Sentry::Envelope::Item->new(
            type    => 'client_report',
            payload => {}
          ));
        }
      );
      my $all_sent = $routes->flush(Sentry::Internal::Deadline->after(5));

      is_deeply [
        [map { $_->[0] } $process->got->@*], scalar $reports->calls->@*,
        requests_of($http),                  $all_sent
        ],
        [[qw(envelope envelope flush)], 0, [], !!1];
    };

    # Not started for it
    it
      'sends the client report itself while the sender process is not running'
      => sub {
        my $process = with_sender_process(Local::FakeSenderProcess->new);
        $routes->send(event('handed over'));
        my $reports
        = spy('Sentry::Internal::Transport::Protocol', 'send_client_report');
        my $all_sent = $routes->flush(Sentry::Internal::Deadline->after(5));

        is_deeply [
          [map { $_->[0] } $process->got->@*],
          scalar $reports->calls->@*,
          $all_sent
        ],
        [[qw(envelope flush)], 1, !!1];
      };

    it 'is false while a stopped sender process has not told' => sub {
      with_sender_process(Local::FakeSenderProcess->new(flushed => !!0));
      $routes->send(event('handed over'));

      ok !$routes->flush(Sentry::Internal::Deadline->after(5));
    };

    it 'is false while the sender process has not sent all' => sub {
      with_sender_process(
        Local::FakeSenderProcess->new(running => !!1, flushed => !!0));
      $routes->send(event('handed over'));

      ok !$routes->flush(Sentry::Internal::Deadline->after(5));
    };

    # E.g. a flush of the application while a request holds sending back
    it 'sends during a request what the sender process did not get' => sub {
      my $process
        = with_sender_process(Local::FakeSenderProcess->new(running => !!1));
      $routes->send(event('handed over'));
      my $hold = Sentry::Internal::Transport::Queue->hold;
      $process->unsent([event('unsent')]);
      my $all_sent = $routes->flush(Sentry::Internal::Deadline->after(5));

      is_deeply [
        requests_of($http), Sentry::Internal::Transport::Queue->size,
        $all_sent
        ],
        [[['inline', 'unsent']], 0, !!1];
    };

    it 'is false while what it left for lack of time waits' => sub {
      $routes->sending_by(
        Sentry::Internal::Deadline->after(0),
        sub { $routes->send(event('late')) }
      );
      my $all_sent = $routes->flush(Sentry::Internal::Deadline->after(0));

      is_deeply [Sentry::Internal::Transport::Queue->size, $all_sent],
        [1, !!0];
    };
  };

  describe 'disconnect' => sub {
    it 'stops the sender process and sends what it did not get' => sub {
      my $process = with_sender_process(Local::FakeSenderProcess->new);
      $routes->send(event('handed over'));
      $process->unsent([event('unsent')]);
      $routes->disconnect;

      is_deeply [$process->stopped, requests_of($http)],
        [!!1, [['inline', 'unsent']]];
    };
  };

  describe 'sending_by' => sub {
    it 'restores the deadline also when the code dies' => sub {
      eval {
        $routes->sending_by(Sentry::Internal::Deadline->after(0),
          sub { die "x\n" });
      };
      $routes->send(event('after'));

      is_deeply [requests_of($http), $routes->send_by],
        [[['inline', 'after']], undef];
    };
  };

  describe 'aggregates_sessions' => sub {
    it 'is true while envelopes go to the sender process' => sub {
      my @aggregates = $routes->aggregates_sessions;
      my $process    = with_sender_process(Local::FakeSenderProcess->new);
      push @aggregates, $routes->aggregates_sessions;
      $routes->send(event('starts it'));
      $http->in_loop(1);
      push @aggregates, $routes->aggregates_sessions;
      $http->in_loop(0);
      $process->usable(!!0);
      push @aggregates, $routes->aggregates_sessions;

      is_deeply \@aggregates, [!!0, !!1, !!0, !!0];
    };
  };

  describe 'is_healthy' => sub {
    it 'is false while a route is not' => sub {
      my @healthy = $routes->is_healthy;
      my $process = with_sender_process(Local::FakeSenderProcess->new);
      $routes->send(event('starts it'));
      push @healthy, $routes->is_healthy;
      $process->healthy(!!0);
      push @healthy, $routes->is_healthy;
      $process->healthy(!!1);
      stub(ref $http->loop, 'is_full', sub (@) { !!1 });
      push @healthy, $routes->is_healthy;

      is_deeply \@healthy, [!!1, !!1, !!0, !!0];
    };
  };
};

describe 'Sentry::Internal::Transport::SenderHost' => sub {
  my $process;

  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $process = with_sender_process(Local::FakeSenderProcess->new);
  };

  after each => sub {
    Sentry::Internal::Process->reset_for_tests;
  };

  it
    'lets the routes that handed a sender an envelope last settle what it leaves'
    => sub {
      my ($first, $second)
      = map { routes_with(Mock::Sentry::Delivery->new) } 1 .. 2;
      my %by = ($first => 'first', $second => 'second');
      my @settled;
      stub('Sentry::Internal::Transport::Routes',
        'settle', sub ($routes, $process) { push @settled, $by{$routes} });
      my $host = 'Sentry::Internal::Transport::SenderHost';

      my @same = map { $host->adopt('key', $_) } $first, $second;
      $host->pump_all;
      $process->unsent([event('unsent')]);
      $host->pump_all;

      is_deeply [$same[0] == $same[1], \@settled], [!!1, ['second']];
    };

  # The parent's sender ends with the parent, not with its children
  it
    'starts anew in a forked child, detached from the senders of its parent' =>
    sub {
      my $host = 'Sentry::Internal::Transport::SenderHost';
      $host->adopt('key', routes_with(Mock::Sentry::Delivery->new));
      my @child
      = in_child(sub { (!!$host->existing('key'), $process->detached) });

      is_deeply [@child, $host->existing('key') == $process,
        $process->detached], [!!0, !!1, !!1, !!0];
    };
};

runtests;
