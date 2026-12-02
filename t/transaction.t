# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Devel::Cycle qw(find_cycle);
use Mock::Sentry::Client;
use Mojo::Util 'dumper';
use Sentry::Scope;
use Sentry::Tracing::Transaction;

describe 'Sentry::Tracing::Transaction' => sub {
  my $tx;
  my $client;

  before each => sub {
    Sentry::Scope->_reset;
    $client = Mock::Sentry::Client->new;
    Sentry::Scope->get_global_scope->set_client($client);
    $tx = Sentry::Tracing::Transaction->new;
  };

  it 'has no reference cycles with child spans' => sub {
    my $child = $tx->start_child({ op => 'child' });
    $child->start_child({ op => 'grandchild' });
    $child->transaction;
    $tx->transaction;

    my $cycles = 0;
    find_cycle($tx, sub { $cycles++ });
    is_deeply [$cycles, $child->transaction == $tx], [0, 1];
  };

  describe 'finish()' => sub {
    it 'does nothing unless sampled' => sub {
      $tx->sampled(0);

      is $tx->finish(),                undef;
      is $client->captured_events->@*, 0;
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

      is_deeply [$client->captured_events->[0]{spans}, $dropped->trace_id],
        [[$child, $grandchild], $tx->trace_id];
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

  it 'set_name()' => sub {
    $tx->set_name('bla');

    is $tx->name, 'bla';
  };
};

runtests;
