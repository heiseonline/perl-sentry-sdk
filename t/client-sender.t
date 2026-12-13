use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::Internal::Client::Sender;
use Sentry::DSN;
use Sentry::Envelope::Item;
use Sentry::Internal::DataCategory;
use Sentry::Internal::ItemType;
use Sentry::Internal::Transport::ClientReports qw(BEFORE_SEND SAMPLE_RATE);
use Sentry::Transport::Memory;

{
  package Local::FailingTransport;
  use parent -norequire, 'Sentry::Transport::Memory';

  sub record_lost_item($self, @) {
    die "no item reports\n";
  }
  sub record_lost_event($self, @) {
    die "no event reports\n";
  }

  # A transport of the application's
  package Local::RecordingTransport;
  use parent -norequire, 'Sentry::Transport::Memory';

  sub record_lost_event($self, @args) {
    push $self->{lost}->@*, [map { [ref \$_, $_] } @args];
    return;
  }
}

sub log_item($body) {
  return Sentry::Envelope::Item->for_batch(Sentry::Internal::ItemType::LOG, [
    { body => $body },
  ]);
}

describe 'Sentry::Internal::Client::Sender' => sub {
  my $transport;

  before each => sub { $transport = Sentry::Transport::Memory->new };

  it 'sends items in envelopes of at most 100, with the headers' => sub {
    Sentry::Internal::Client::Sender->new(
      transport => $transport,
      dsn => Sentry::DSN->parse('https://key@sentry.example/42')->value,
      sdk => { name => 'sentry.perl', version => '2.0.0' },
    )->send_items(map { log_item($_) } 1 .. 150);

    my $headers = {
      dsn => 'https://key@sentry.example/42',
      sdk => { name => 'sentry.perl', version => '2.0.0' },
    };
    is_deeply
      [map { [$_->headers, scalar $_->items->@*] } $transport->envelopes->@*],
      [[$headers, 100], [$headers, 50]];
  };

  it 'records what was lost for the client reports' => sub {
    my $sender = Sentry::Internal::Client::Sender->new(transport => $transport);
    $sender->record_lost_item(
      BEFORE_SEND,
      Sentry::Envelope::Item->new(type => Sentry::Internal::ItemType::EVENT),
    );
    $sender->record_lost_event(
      SAMPLE_RATE,
      Sentry::Internal::DataCategory::TRANSACTION,
      2,
    );

    is_deeply $transport->discarded_events, [
      { reason => 'before_send', category => 'error', quantity => 1 },
      { reason => 'sample_rate', category => 'transaction', quantity => 2 },
    ];
  };

  it 'hands transports the categories as plain strings' => sub {
    my $transport = Local::RecordingTransport->new;
    my $sender = Sentry::Internal::Client::Sender->new(transport => $transport);
    $sender->record_lost_event(
      SAMPLE_RATE,
      Sentry::Internal::DataCategory::SPAN,
      3,
    );
    $sender->record_lost_event(SAMPLE_RATE, 'span', 3);

    is_deeply $transport->{lost}, [
      ([[SCALAR => 'sample_rate'], [SCALAR => 'span'], [SCALAR => 3]]) x 2,
    ];
  };

  it 'logs instead of dying if recording a loss fails' => sub {
    my $sender = Sentry::Internal::Client::Sender->new(
      transport => Local::FailingTransport->new,
    );
    my $stderr = stderr_of {
      $sender->record_lost_item(BEFORE_SEND, log_item('dropped'));
      $sender->record_lost_event(
        SAMPLE_RATE,
        Sentry::Internal::DataCategory::TRANSACTION,
      );
    };

    is $stderr,
      "[Sentry] ERROR: Recording a discard failed: no item reports\n" .
        "[Sentry] ERROR: Recording a discard failed: no event reports\n";
  };
};

runtests;
