use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::Internal::ItemType;
use Sentry::Internal::Transport::SenderProcess::Batches;

use constant {
  LOG => Sentry::Internal::ItemType::LOG,
  TRACE_METRIC => Sentry::Internal::ItemType::TRACE_METRIC,
};

# Spec: telemetry/logs/#buffering, across the requests of a worker
describe 'Sentry::Internal::Transport::SenderProcess::Batches' => sub {
  my $batches;

  # An envelope of the worker as the sender process parses it: payloads
  # are bytes
  my sub handed_over($type, @bodies) {
    my $envelope = Sentry::Envelope->new(headers => {
      dsn => 'http://key@sentry.example/1',
      sdk => { name => 's' },
    });
    $envelope->add_item(
      Sentry::Envelope::Item->for_batch($type => [
        map { { body => $_ } } @bodies,
      ]),
    );
    return Sentry::Envelope->parse($envelope->serialize);
  }

  # Item type, count and dsn of each batch's envelope, its bodies, and the
  # numbers of the worker's envelopes they came in
  my sub summary(@taken) {
    return [
      map {
        my $envelope = $_->{envelope};
        my $item = $envelope->items->[0];
        [
          $item->type,
          $item->headers->{item_count},
          $envelope->headers->{dsn},
          [map { $_->{body} } $item->payload->{items}->@*],
          $_->{numbers},
        ];
      } @taken,
    ];
  }

  my $dsn = 'http://key@sentry.example/1';

  before each => sub {
    $batches = Sentry::Internal::Transport::SenderProcess::Batches->new(
      interval => 5,
    );
  };

  it 'batches logs and metrics of many envelopes, each until due' => sub {
    my $mixed = handed_over(LOG, 'a');
    $mixed->add_item(
      Sentry::Envelope::Item->new(
        type => Sentry::Internal::ItemType::EVENT,
        payload => {},
      ),
    );
    my @kept = (
      [$batches->take_from($mixed, 1, 0)],
      [$batches->take_from(handed_over(LOG, 'b', 'c'), 2, 1)],
      [$batches->take_from(handed_over(TRACE_METRIC, 'm'), 3, 2)],
    );

    is_deeply
      [
        \@kept,
        [map { $_->type } $mixed->items->@*],
        [$batches->take_full],
        $batches->due_at,
        summary($batches->take_due(4.9)),
        summary($batches->take_due(5)),
        summary($batches->take_due(7)),
        $batches->is_empty,
      ],
      [
        [[1], [2], [1]],
        ['event'],
        [],
        5,
        [],
        [['log', 3, $dsn, ['a', 'b', 'c'], [1, 2, 2]]],
        [['trace_metric', 1, $dsn, ['m'], [3]]],
        !!1,
      ];
  };

  it 'has 100 full, the rest waits' => sub {
    my @kept = $batches->take_from(
      handed_over(LOG, map { "l$_" } 1 .. 150),
      7,
      0,
    );

    is_deeply
      [\@kept, summary($batches->take_full), summary($batches->take_all)],
      [
        [150],
        [['log', 100, $dsn, [map { "l$_" } 1 .. 100], [(7) x 100]]],
        [['log', 50, $dsn, [map { "l$_" } 101 .. 150], [(7) x 50]]],
      ];
  };

  it 'returns the items it cannot read, keeping the others' => sub {
    my $envelope = handed_over(LOG, 'ok');
    my $broken = Sentry::Envelope::Item->new(
      type => TRACE_METRIC,
      headers => { item_count => 2 },
      payload => '{"items": [',
    );
    $envelope->add_item($broken);
    my ($kept, @broken) = $batches->take_from($envelope, 4, 0);

    is_deeply [$kept, \@broken, summary($batches->take_all)],
      [1, [$broken], [['log', 1, $dsn, ['ok'], [4]]]];
  };

  # The sender process of a worker of a version before batching, which
  # tells no batch_flush_interval: sent as they come, as before
  it 'with no interval, has everything due at once' => sub {
    $batches = Sentry::Internal::Transport::SenderProcess::Batches->new(
      interval => 0,
    );
    $batches->take_from(handed_over(LOG, 'a'), 1, 3);

    is_deeply [$batches->due_at, summary($batches->take_due(3))],
      [3, [['log', 1, $dsn, ['a'], [1]]]];
  };
};

runtests;
