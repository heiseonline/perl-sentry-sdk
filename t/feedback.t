use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture         qw(stderr_of);
use Local::Scopes          qw(fresh_scopes);
use Sentry::Internal::JSON qw(decode_json);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

my $transport;

sub init (%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({ transport => $transport, %options });
  return;
}

# The envelopes as Sentry gets them, without the trace and the SDK, which
# other tests check
sub sent () {
  return [
    map {
      my ($header, @lines) = split /\n/, $_->serialize;
      my %header = decode_json($header)->%*;
      delete @header{qw(trace sdk)};
      [\%header, map { decode_json($_) } @lines];
    } $transport->envelopes->@*
  ];
}

describe 'Sentry::SDK->capture_feedback' => sub {
  before each => sub {
    fresh_scopes();
    init();
  };

  # https://develop.sentry.dev/sdk/telemetry/feedbacks/#capture-feedback
  it 'sends a feedback event with the data of the scopes' => sub {
    my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
    Sentry::SDK->set_tag(page => 'checkout');
    my $error_id = Sentry::SDK->capture_message('failed');
    $transport->clear;

    my $event_id = Sentry::SDK->capture_feedback({
      message             => 'The button does nothing',
      name                => 'Jane',
      contact_email       => 'jane@example.com',
      url                 => 'https://example.com/checkout',
      associated_event_id => $error_id,
      replay_id           => '82840977e85b4ed3bc27f7b5b25cec15',
    });
    my ($envelope) = sent->@*;
    my $event = $envelope->[2];

    is_deeply [
      $envelope->[0], { type => $envelope->[1]{type} },
      $event->{type}, $event->{level},
      $event->{tags}, $event->{contexts}{feedback},
      Sentry::SDK->last_event_id,
      ],
      [
        { event_id => $event_id, sent_at => '2026-01-01T00:00:00.000Z' },
        { type     => 'feedback' },
        'feedback',
        'info',
        { page => 'checkout' },
        {
          message             => 'The button does nothing',
          name                => 'Jane',
          contact_email       => 'jane@example.com',
          url                 => 'https://example.com/checkout',
          associated_event_id => $error_id,
          replay_id           => '82840977e85b4ed3bc27f7b5b25cec15',
        },
        $error_id,
      ];
  };

  it
    'is neither sampled nor filtered by before_send, but by before_send_feedback'
    => sub {
      my @called;
      init(
        sample_rate       => 0,
        attach_stacktrace => 1,
        before_send => sub ($event, $) { push @called, 'before_send'; $event },
        before_send_feedback => sub ($event, $hint) {
          push @called, 'before_send_feedback';
          return $event->{contexts}{feedback}{message} eq 'drop'
          ? undef
          : $event;
        },
      );
      my @ids
      = map { Sentry::SDK->capture_feedback({ message => $_ }) } qw(keep drop);

      is_deeply [
        \@called, !!defined $ids[0],
        $ids[1],
        !!exists $transport->envelopes->[0]->items->[0]->payload->{threads},
        $transport->discarded_events
      ],
      [
        [qw(before_send_feedback before_send_feedback)],
        !!1, undef, !!0,
        [{ reason => 'before_send', category => 'feedback', quantity => 1 }],
      ];
    };

  it 'does not count as an error of the session' => sub {
    init(
      release              => '1.0',
      before_send_feedback => sub ($event, $) {
        $event->{level} = 'error';
        return $event;
      }
    );
    Sentry::SDK->capture_feedback({ message => 'Broken' });
    my $session = Sentry::Scope->get_isolation_scope->session;

    is_deeply [$session->status, $session->errors,
      scalar $transport->envelopes->@*],
      ['ok', 0, 1];
  };

  it 'sends attachments of the hint and the scope' => sub {
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->add_attachment({ bytes => 'state', filename => 'state.txt' });
    });
    Sentry::SDK->capture_feedback({ message => 'see screenshot' },
      { attachments => [{ bytes => 'png', filename => 'screen.png' }] });

    is_deeply [map { [$_->type, $_->headers] }
        $transport->envelopes->[0]->items->@*],
      [
        [feedback => {}],
        [
          attachment =>
          { filename => 'screen.png', content_type => 'image/png' }
        ],
        [
          attachment =>
          { filename => 'state.txt', content_type => 'text/plain' }
        ],
      ];
  };

  # https://develop.sentry.dev/sdk/telemetry/feedbacks/: validated as
  # sent, after the hooks; what fails is dropped and counted
  it 'drops invalid feedback, counted, and reports what it fixes' => sub {
    my (@ids, $stderr);
    $stderr = stderr_of {
      @ids = map { Sentry::SDK->capture_feedback($_) } { name => 'Jane' },
        { message => " \n" },
        { message => 'x' x 4097, mood => 'bad', email => 'jane@example.com' },
        { message => 'linked', associated_event_id => 'not-an-id' },

        # The nil UUID names no event; dashes only where UUIDs have them
        { message => 'linked', associated_event_id => '0' x 32 },
        {
          message             => 'linked',
          associated_event_id => '9ec7-9c33ec9942ab8353589fcb2e04dc'
        },
        { message => 'x' x 4096 },
        {
          message             => 'linked',
          associated_event_id => '9EC79C33-ec99-42ab-8353-589fcb2e04dc',
        };
    };

    is_deeply [
      [map {defined} @ids],
      [
        map { [length $_->{message}, $_->{associated_event_id}] }
        map { $_->{contexts}{feedback} } $transport->feedback->@*
      ],
      [split /\n/, $stderr],
      $transport->discarded_events
      ],
      [
        [!!0, !!0, !!0, !!0, !!0, !!0, !!1, !!1],
        [[4096, undef], [6, '9ec79c33ec9942ab8353589fcb2e04dc']],
        [
          '[Sentry] WARNING: Dropping feedback: it has no message',
          '[Sentry] WARNING: Ignoring unknown feedback fields email mood',
          '[Sentry] WARNING: Dropping feedback: its message is longer than'
          . ' 4096 characters, which Sentry rejects',
          q{[Sentry] WARNING: Dropping feedback: its associated_event_id }
          . q{'not-an-id' is no event id},
          (
            map {
                q{[Sentry] WARNING: Dropping feedback: its associated_event_id }
              . qq{'$_' is no event id}
            } '0' x 32,
            '9ec7-9c33ec9942ab8353589fcb2e04dc'
          ),
        ],
        [{ reason => 'invalid', category => 'feedback', quantity => 6 }]
      ];
  };

  # The limit of the spec, not max_value_length
  it 'sends messages up to 4096 characters whole' => sub {
    init(max_value_length => 10);

    Sentry::SDK->capture_feedback({ message => 'x' x 4096 });

    is length $transport->feedback->[0]{contexts}{feedback}{message}, 4096;
  };

  it 'validates what before_send_feedback returns' => sub {
    init(
      before_send_feedback => sub ($event, $hint) {
        $event->{contexts}{feedback}{message} //= 'added';
        return $event;
      }
    );

    my $id = Sentry::SDK->capture_feedback({ name => 'Jane' });

    is_deeply [defined $id, $transport->feedback->[0]{contexts}{feedback}],
      [!!1, { name => 'Jane', message => 'added' }];
  };
};

runtests;
