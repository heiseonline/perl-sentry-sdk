use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::Hub;
use Sentry::Hub::Scope;
use Test::Exception;
use Test::Spec;

describe 'Sentry::Hub' => sub {
  my $hub;

  before each => sub {
    $hub = Sentry::Hub->get_current_hub();
    $hub->reset();
    $hub->client(undef);
  };

  describe 'with_scope()' => sub {
    it 'propagates exceptions and pops the scope' => sub {
      throws_ok {
        $hub->with_scope(sub ($scope) {
          die "boom\n";
        })
      }
      qr/^boom$/;

      is scalar $hub->scopes->@*, 1;
    };

    it 'returns the result of the callback' => sub {
      is $hub->with_scope(sub ($scope) {42}), 42;
    };
  };

  describe 'run_in_scope()' => sub {
    it 'makes the scope current, returns the result and pops it' => sub {
      my $scope = Sentry::Hub::Scope->new;
      my $current;
      my $result = $hub->run_in_scope($scope,
        sub ($given) { $current = $hub->get_current_scope; 42 });

      is_deeply [$current == $scope, $result, scalar $hub->scopes->@*],
        [1, 42, 1];
    };

    it 'pops the scope on exceptions' => sub {
      throws_ok {
        $hub->run_in_scope(Sentry::Hub::Scope->new, sub { die "boom\n" })
      }
      qr/^boom$/;
      is scalar $hub->scopes->@*, 1;
    };
  };

  it 'get_current_scope() uses the scopes of the hub instance' => sub {
    my $other = Sentry::Hub->new;

    ok $other->get_current_scope != $hub->get_current_scope;
  };

  describe 'last_event_id()' => sub {
    my $transport;

    before each => sub {
      $transport = Mock::Sentry::Transport::HTTP->new;
      $hub->client(Sentry::Client->new(
        _transport => $transport,
        _options   => {
          before_send => sub ($event, $hint) {
            $event->{message} eq 'drop' ? undef : $event;
          }
        },
      ));
    };

    it 'is the id of the last sent event' => sub {
      my $event_id = $hub->capture_message('keep');
      $hub->capture_message('drop');

      is_deeply [$event_id, $hub->last_event_id],
        [$transport->events_sent->[0]{event_id}, $event_id];
    };

    it 'is not changed by transactions' => sub {
      my $event_id = $hub->capture_message('keep');
      my $transaction_id
        = $hub->capture_event({ type => 'transaction', transaction => 'tx' });

      is_deeply [$hub->last_event_id, defined $transaction_id ? 1 : 0],
        [$event_id, 1];
    };

    it 'is undef without client' => sub {
      $hub->client(undef);
      $hub->_last_event_id(undef);

      is_deeply [$hub->capture_message('foo'), $hub->last_event_id],
        [undef, undef];
    };
  };

  describe 'start_transaction()' => sub {

    sub sampling ($transaction) {
      return [
        $transaction->sampled,         $transaction->sample_rate,
        $transaction->sampling_method, $transaction->tags
      ];
    }

    before each => sub {
      $hub->client(
        Sentry::Client->new(_options => { traces_sample_rate => 1 }));
    };

    it 'samples with traces_sample_rate' => sub {
      is_deeply sampling($hub->start_transaction({ name => 'foo' })),
        [1, 1, 'client_rate', {}];
    };

    it 'keeps an explicit sampling decision' => sub {
      is_deeply sampling($hub->start_transaction({ sampled => 0 })),
        [0, 0, 'explicitly_set', {}];
    };

    it 'inherits the sampling decision of the parent' => sub {
      is_deeply sampling($hub->start_transaction({ parent_sampled => 1 })),
        [1, 1, 'inheritance', {}];
    };

    it 'passes max_spans to the transaction' => sub {
      $hub->client->get_options->{max_spans} = 5;

      is $hub->start_transaction({})->max_spans, 5;
    };

    it 'sends the sample rate of the trace with its events' => sub {
      my $transport = Mock::Sentry::Transport::HTTP->new;
      $hub->client(Sentry::Client->new(
        _options   => { traces_sample_rate => 0.75 },
        _transport => $transport,
      ));
      my $transaction = $hub->start_transaction({});
      $transaction->sampled(1)->sample_rate(0.75);
      $hub->get_current_scope->set_span($transaction);

      $hub->capture_message('in the transaction');
      $transaction->finish;

      my $sampling = { sample_rate => '0.75', sampled => 'true' };
      is_deeply [
        $transport->sampling_contexts,
        [
          map { exists $_->{contexts}{trace}{dynamic_sampling_context} }
            $transport->events_sent->@*
        ]
        ],
        [[$sampling, $sampling], ['', '']];
    };

    it 'returns an unsampled transaction without a client' => sub {
      $hub->client(undef);

      my $transaction = $hub->start_transaction({ name => 'foo' });

      isa_ok $transaction, 'Sentry::Tracing::Transaction';
      is $transaction->sampled, 0;
    };
  };
};

runtests;
