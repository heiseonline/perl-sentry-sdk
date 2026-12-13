use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Transport::SenderProcess::Frame qw(
  frame READY ready_payload
);
use Sentry::Internal::Transport::SenderProcess::Stopped;
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);

# A worker's end of a socket to a sender stopped before it was ready, and
# the sender's end
sub stopped(@got) {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC or
    die "socketpair: $!";
  $worker->blocking(0);
  return (
    Sentry::Internal::Transport::SenderProcess::Stopped->after_stop(
      $worker,
      @got,
    ),
    $sender,
  );
}

# What it made of what the sender told, after each piece
sub heard($stopped, $sender, @pieces) {
  return [
    map {
      syswrite $sender, $_ if length;
      [$stopped->hear, $stopped->left_because, !!$stopped->socket];
    } @pieces,
  ];
}

describe 'Sentry::Internal::Transport::SenderProcess::Stopped' => sub {
  it 'tells the sender to end once it read all' => sub {
    my (undef, $sender) = stopped();

    is sysread($sender, my $read, 1), 0;
  };

  it 'leaves what it got to a sender that gets ready, however split' => sub {
    my ($stopped, $sender) = stopped('envelope');
    my $ready = frame(READY, ready_payload(42, 1, 0, 1));

    is_deeply heard($stopped, $sender, substr($ready, 0, 3), substr($ready, 3)),
      [[!!0, undef, !!1], [!!1, undef, !!0]];
  };

  it 'tells why a declining sender leaves what it got' => sub {
    my ($stopped, $sender) = stopped('envelope');

    is_deeply
      [
        heard($stopped, $sender, frame(READY, ready_payload(42, undef, 2, 3))),
        $stopped->got,
      ],
      [
        [
          [
            !!1,
            'The sender process speaks protocols 2 to 3, this process 0 to 1',
            !!0,
          ],
        ],
        ['envelope'],
      ];
  };

  it 'leaves what it got if the sender ends before it was ready' => sub {
    my ($stopped, $sender) = stopped('envelope');
    close $sender;

    is_deeply heard($stopped, $sender, ''), [
      [!!1, 'The sender process ended before it was ready', !!0],
    ];
  };
};

runtests;
