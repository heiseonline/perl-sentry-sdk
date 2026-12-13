use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Recipe qw(recipe);
use Sentry::Internal::Client::Cores ();
use Sentry::Envelope;
use Sentry::SDK;

{
  package My::Queue;
  use Sentry::Internal::Base;

  our @Pushed;

  sub push($class, $queue, $message) {
    push @Pushed, [$queue, $message];
    return;
  }
}

describe 'Recipe: send envelopes your own way' => sub {
  after each => sub {
    Sentry::SDK->close;
    @My::Queue::Pushed = ();
  };

  it 'hands every envelope to the transport, also on flush and close' => sub {
    local $ENV{SENTRY_DSN} = 'https://key@sentry.example.com/1';
    eval recipe('custom-transport') . "\n;1" or die $@;

    my $event_id = Sentry::SDK->capture_message('queued');
    Sentry::SDK->flush;
    Sentry::Internal::Client::Cores->current->disconnect;

    is_deeply
      [
        map {
          [$_->[0], Sentry::Envelope->parse($_->[1])->headers->{event_id}]
        } @My::Queue::Pushed,
      ],
      [['sentry', $event_id]];
  };

  it 'is refused at init if it cannot send' => sub {
    {
      package My::SilentQueue;
      use parent -norequire, 'Sentry::Transport';
    }

    like dies { Sentry::SDK->init({ transport => 'My::SilentQueue' }) },
      qr/\AInvalid option transport, 'My::SilentQueue': does not implement send_envelope/;
  };
};

runtests;
