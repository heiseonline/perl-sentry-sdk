use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Scopes qw(fresh_scopes);
use Mock::Sentry::Client;
use Scalar::Util qw(weaken);
use Sentry::Scope;
use Sentry::Tracing::Transaction;

describe 'Sentry::Tracing::Transaction' => sub {
  my $tx;
  my $client;

  before each => sub {
    fresh_scopes();
    $client = Mock::Sentry::Client->new;
    Sentry::Scope->get_global_scope->set_client($client);
    $tx = Sentry::Tracing::Transaction->new;
  };

  it 'is freed with its child spans' => sub {
    my $child      = $tx->start_child({ op => 'child' });
    my $grandchild = $child->start_child({ op => 'grandchild' });
    my $belongs    = $grandchild->transaction == $tx;

    weaken(my $weak_tx         = $tx);
    weaken(my $weak_child      = $child);
    weaken(my $weak_grandchild = $grandchild);
    undef $_ for $tx, $child, $grandchild;

    is_deeply [$belongs, $weak_tx, $weak_child, $weak_grandchild],
      [1, undef, undef, undef];
  };

  describe 'finish()' => sub {
    it 'does nothing unless sampled' => sub {
      $tx->sampled(0);

      is $tx->finish(),                undef;
      is $client->captured_events->@*, 0;
    };

    it 'counts unsampled transactions while tracing is enabled' => sub {
      $tx->sampled(0)->start_child({ op => 'child' });
      $tx->finish();
      $client->options({ traces_sample_rate => 0 });
      $tx = Sentry::Tracing::Transaction->new(sampled => 0);
      $tx->start_child({ op => 'child' })
        ->start_child({ op => 'grandchild' });
      $tx->finish();

      is_deeply $client->lost_events,
        [[sample_rate => 'transaction'], [sample_rate => span => 3]];
    };

    # A long job may start thousands of spans that are never sent
    it 'keeps no spans of unsampled transactions, but counts them' => sub {
      $client->options({ traces_sample_rate => 0 });
      $tx = Sentry::Tracing::Transaction->new(sampled => 0, max_spans => 3);
      my @children = map { $tx->start_child({ op => 'child' }) } 1 .. 5;
      $_->start_child({ op => 'grandchild' }) for @children;
      $tx->finish();

      is_deeply [$tx->spans, [map { $_->spans } @children],
        $client->lost_events],
        [
          [],
          [([]) x 5],
          [[sample_rate => 'transaction'], [sample_rate => span => 11]]
        ];
    };

    it 'sends only finished spans' => sub {
      $tx->sampled(1);
      my $finished = $tx->start_child({ op => 'finished' });
      $finished->finish;
      $tx->start_child({ op => 'unfinished' });

      $tx->finish();

      is_deeply $client->captured_events->[0]{spans}, [$finished];
    };

    it 'records at most max_spans spans' => sub {
      $tx->sampled(1)->max_spans(2);
      my $child      = $tx->start_child({ op => 'child' });
      my $grandchild = $child->start_child({ op => 'grandchild' });
      my $dropped    = $child->start_child({ op => 'dropped' });
      $_->finish for $child, $grandchild, $dropped;

      $tx->finish();

      is_deeply [
        $client->captured_events->[0]{spans}, $dropped->trace_id,
        $client->lost_events
        ],
        [[$child, $grandchild], $tx->trace_id,
          [[buffer_overflow => span => 1]]];
    };

    it 'sends the transaction once' => sub {
      $tx->sampled(1);
      $tx->finish();
      my $timestamp = $tx->timestamp;
      $tx->finish();

      is_deeply [scalar $client->captured_events->@*, $tx->timestamp],
        [1, $timestamp];
    };

    it 'captures the event in the current scope' => sub {
      $tx->sampled(1);
      $tx->set_name('foo');

      Sentry::Scope->with_scope(sub ($scope) {
        $scope->set_tag(in => 'scope');
        $tx->finish();
      });

      is_deeply [
        [map { $_->{transaction} } $client->captured_events->@*],
        $client->_captured_message->{scope}->tags
        ],
        [['foo'], { in => 'scope' }];
    };
  };

  it 'set_name() renames it, with source custom unless given' => sub {
    my $renamed = Sentry::Tracing::Transaction->new;
    $tx->set_name('bla');
    $renamed->set_name('GET /users/:id', 'route');

    is_deeply [map { [$_->name, $_->source] } $tx, $renamed],
      [['bla', 'custom'], ['GET /users/:id', 'route']];
  };
};

runtests;
