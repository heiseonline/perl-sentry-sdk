use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Envelope;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Transport::Memory;

describe 'Sentry::Transport::Memory' => sub {
  my $transport;

  before each => sub {
    Sentry::Scope->_reset;
    $transport = Sentry::Transport::Memory->new;
  };

  it 'receives the envelopes of a client without DSN' => sub {
    Sentry::SDK->init({ transport => $transport });
    my $event_id = Sentry::SDK->capture_message('hello');

    my $envelope = $transport->envelopes->[0];
    is_deeply [
      scalar $transport->envelopes->@*,
      [sort keys $envelope->headers->%*],
      { $envelope->headers->%{qw(event_id sdk)} },
      [map { $_->type } $envelope->items->@*],
      [map { $_->{message} } $transport->events->@*],
      ],
      [
        1,
        [qw(event_id sdk trace)],
        {
          event_id => $event_id,
          sdk => { name => 'sentry.perl', version => "$Sentry::SDK::VERSION" }
        },
        ['event'],
        ['hello']
      ];
  };

  it 'tells errors and messages from transactions' => sub {
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
    my $transaction = Sentry::SDK->start_transaction({ name => 'job' });
    Sentry::SDK->capture_message('hello');
    $transaction->finish;

    is_deeply [
      [map { $_->{message} } $transport->events->@*],
      [map { $_->{transaction} } $transport->transactions->@*],
      ],
      [['hello'], ['job']];
  };

  it 'is created from a class name' => sub {
    Sentry::SDK->init({ transport => 'Sentry::Transport::Memory' });
    Sentry::SDK->capture_message('hello');

    is_deeply [
      ref Sentry::SDK->get_client->transport,
      Sentry::SDK->get_client->transport->events->[0]{message}
      ],
      ['Sentry::Transport::Memory', 'hello'];
  };

  it 'keeps the discards' => sub {
    my $transaction = Sentry::Envelope->for_event(
      { type => 'transaction', spans => [{}, {}] }, undef);
    $transport->record_lost_envelope(sample_rate => $transaction);
    $transport->record_lost_event(before_send => 'error');
    $transport->record_lost_event(before_send => 'error', 2);

    is_deeply $transport->discarded_events,
      [
        { reason => 'before_send', category => 'error',       quantity => 3 },
        { reason => 'sample_rate', category => 'span',        quantity => 3 },
        { reason => 'sample_rate', category => 'transaction', quantity => 1 },
      ];
  };

  it 'forgets everything on clear' => sub {
    $transport->send_envelope(Sentry::Envelope->for_event({}, undef));
    $transport->record_lost_event(before_send => 'error');
    $transport->clear;

    is_deeply [$transport->envelopes, $transport->discarded_events], [[], []];
  };

  it 'rejects unknown attributes' => sub {
    eval { Sentry::Transport::Memory->new(envelope => []) };

    like $@, qr/unknown attributes envelope/;
  };
};

runtests;
