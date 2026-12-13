use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Scopes qw(fresh_scopes);
use Sentry::Internal::Client::Cores ();
use Sentry::Envelope;
use Sentry::Internal::Event;
use Sentry::Envelope::Item;
use Sentry::Internal::DataCategory;
use Sentry::Internal::ItemType;
use Sentry::Internal::Transport::ClientReports qw(BEFORE_SEND SAMPLE_RATE);
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Transport::Memory;

describe 'Sentry::Transport::Memory' => sub {
  my $transport;

  before each => sub {
    fresh_scopes();
    $transport = Sentry::Transport::Memory->new;
  };

  it 'receives the envelopes of a client without DSN' => sub {
    Sentry::SDK->init({ transport => $transport });
    my $event_id = Sentry::SDK->capture_message('hello');

    my $envelope = $transport->envelopes->[0];
    is_deeply
      [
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
          sdk => { name => 'sentry.perl', version => "$Sentry::SDK::VERSION" },
        },
        ['event'],
        ['hello'],
      ];
  };

  it 'tells errors and messages from spans' => sub {
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
    my $root = Sentry::SDK->start_span({ name => 'job' });
    Sentry::SDK->start_span({ name => 'query' })->end;
    Sentry::SDK->capture_message('hello');
    $root->end;

    is_deeply
      [
        [map { $_->{message} } $transport->events->@*],
        [map { $_->{name} } $transport->spans->@*],
        [map { $_->{name} } $transport->root_spans->@*],
      ],
      [['hello'], ['query', 'job'], ['job']];
  };

  it 'unpacks batches and finds the attachments of an event' => sub {
    my $batch = sub ($type, @items) {
      $transport->send_envelope(
        Sentry::Envelope->for_items(
          undef,
          undef,
          Sentry::Envelope::Item->for_batch($type, \@items),
        ),
      );
    };
    $batch->(Sentry::Internal::ItemType::LOG, { body => 'a' }, { body => 'b' });
    $batch->(Sentry::Internal::ItemType::TRACE_METRIC, { name => 'm' });
    $batch->(Sentry::Internal::ItemType::LOG, { body => 'c' });
    my $attachment = Sentry::Envelope::Item->new(
      type => Sentry::Internal::ItemType::ATTACHMENT,
      headers => { filename => 'a.txt' },
      payload => 'abc',
    );
    $transport->send_envelope(
      Sentry::Internal::Event->from_hash({
        event_id => 'e1',
        type => 'feedback',
      })->to_envelope(undef, undef, $attachment),
    );
    $transport->send_envelope(
      Sentry::Internal::Event->from_hash({ event_id => 'e2' })->to_envelope(
        undef,
      ),
    );

    is_deeply
      [
        $transport->logs,
        $transport->metrics,
        [map { $_->{event_id} } $transport->feedback->@*],
        $transport->attachments({ event_id => 'e1' }),
        $transport->attachments({ event_id => 'e2' }),
      ],
      [
        [{ body => 'a' }, { body => 'b' }, { body => 'c' }],
        [{ name => 'm' }],
        ['e1'],
        [{ filename => 'a.txt', bytes => 'abc' }],
        [],
      ];
  };

  it 'is created from a class name' => sub {
    Sentry::SDK->init({ transport => 'Sentry::Transport::Memory' });
    Sentry::SDK->capture_message('hello');

    is_deeply
      [
        ref Sentry::Internal::Client::Cores->current->transport,
        Sentry::Internal::Client::Cores->current->transport->events->[0]{message},
      ],
      ['Sentry::Transport::Memory', 'hello'];
  };

  it 'keeps the discards' => sub {
    my $spans = Sentry::Envelope->for_items(
      undef,
      undef,
      Sentry::Envelope::Item->for_spans([{}, {}]),
    );
    $transport->record_lost_envelope(SAMPLE_RATE, $spans);
    $transport->record_lost_event(
      BEFORE_SEND,
      Sentry::Internal::DataCategory::ERROR,
    );
    $transport->record_lost_event(
      BEFORE_SEND,
      Sentry::Internal::DataCategory::ERROR,
      2,
    );

    is_deeply $transport->discarded_events, [
      { reason => 'before_send', category => 'error', quantity => 3 },
      { reason => 'sample_rate', category => 'span', quantity => 2 },
    ];
  };

  # As a transport of the application's gets them: strings
  it 'takes the categories Sentry knows as strings, warns once about others' => sub {
    my $stderr = stderr_of {
      $transport->record_lost_event(BEFORE_SEND, 'error');
      $transport->record_lost_event(BEFORE_SEND, 'errors', 2) for 1 .. 2;
      $transport->record_lost_event(BEFORE_SEND, undef);
    };

    is_deeply [$transport->discarded_events, $stderr],
      [
        [{ reason => 'before_send', category => 'error', quantity => 1 }],
        "[Sentry] WARNING: Ignoring discarded data of unknown category errors\n" .
          "[Sentry] WARNING: Ignoring discarded data of unknown category undef\n",
      ];
  };

  it 'forgets everything on clear' => sub {
    $transport->send_envelope(
      Sentry::Internal::Event->from_hash({})->to_envelope(undef),
    );
    $transport->record_lost_event(
      BEFORE_SEND,
      Sentry::Internal::DataCategory::ERROR,
    );
    $transport->clear;

    is_deeply [$transport->envelopes, $transport->discarded_events], [[], []];
  };

  it 'rejects unknown arguments' => sub {
    eval { Sentry::Transport::Memory->new(envelope => []) };

    like $@,
      qr/\ASentry::Transport::Memory: unknown arguments envelope at \Q${\ __FILE__}\E line/;
  };

  it 'rejects unknown arguments also for subclasses of the application' => sub {
    {
      package Local::RecordingTransport;
      use parent -norequire, 'Sentry::Transport::Memory';
    }
    eval { Local::RecordingTransport->new(envelope => []) };

    like $@, qr/\ALocal::RecordingTransport: unknown arguments envelope at/;
  };
};

runtests;
