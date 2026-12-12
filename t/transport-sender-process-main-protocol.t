use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use IO::Select ();
use Local::SenderMain;
use Sentry::Envelope;
use Sentry::Internal::Event;
use Sentry::Internal::JSON qw(encode_json);
use Sentry::Internal::Transport::SenderProcess::Frame
  qw(CONFIG DONE ENVELOPE FLUSH FLUSHED READY frame);
use Sentry::Test::Server;

# The sender process as its worker speaks to it: how it reads the frames
# off the socket

sub config ($sentry, %options) {
  return frame(
    CONFIG,
    encode_json({
      dsn                         => $sentry->dsn,
      sentry_client               => 'sentry.perl/test',
      http_timeout                => 2,
      transport_compression_level => 0,
      send_client_reports         => 0,
      shutdown_timeout            => 2,
      %options,
    })
  );
}

sub event ($message) {
  return frame(
    ENVELOPE,
    Sentry::Envelope->new->add_item(
      Sentry::Internal::Event->from_hash({ message => $message })
        ->to_envelope_item
    )->serialize
  );
}

sub messages ($sentry) { [map { $_->{message} } $sentry->events->@*] }

describe 'Sentry::Internal::Transport::SenderProcess::Main' => sub {
  it 'reads frames however the socket splits them' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $sender = Local::SenderMain->start;
    $sender->dribble_frames(config($sentry), event('split'), frame(FLUSH, 1));
    my ($told, $logged) = $sender->end;

    is_deeply [$told, messages($sentry), $logged],
      [[[READY, $sender->pid], [DONE, 1], [FLUSHED, 1]], ['split'], ''];
  };

  it 'handles no frame its worker cut off by ending' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $sender = Local::SenderMain->start;
    my $cut    = event('cut');
    $sender->write_frames(config($sentry), event('whole'), substr $cut, 0,
      length($cut) / 2);
    my ($told, $logged) = $sender->end;

    is_deeply [$told, messages($sentry), $logged],
      [[[READY, $sender->pid], [DONE, 1]], ['whole'], ''];
  };

  # Some systems tell the sender the connection was reset
  it 'ends quietly when its worker goes without reading what it told' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $sender = Local::SenderMain->start;
    $sender->write_frames(config($sentry), frame(FLUSH, 1));
    IO::Select->new($sender->worker)->can_read(5);
    my ($told, $logged) = $sender->abandon;

    is_deeply [$told, $logged], [[], ''];
  };
};

runtests;
