use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Spec ();
use POSIX ();
use Sentry::Internal::Transport::SenderProcess::Frame qw(
  agreed_protocol BATCHED CONFIG config_payload declined_because DONE ENVELOPE
  FLUSH FLUSHED frame NEWEST_PROTOCOL OLDEST_PROTOCOL parse_config parse_ready
  READ_END READ_FAILED READ_NOTHING_YET READ_SOME read_frames READY
  ready_payload SESSIONS THROTTLED_FOR
);
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);
use Time::HiRes ();

# The messages between a worker and its sender process
describe 'Sentry::Internal::Transport::SenderProcess::Frame' => sub {
  # Workers and senders of other SDK versions read them: a change must be
  # a new protocol version (see NEWEST_PROTOCOL), and these tests say so
  describe 'the wire format' => sub {
    it 'has the frames it had, as bytes' => sub {
      my @types = grep {
        /\A[A-Z_]+\z/ && !/\A(?:READ_|[A-Z]+_PROTOCOL)/
      } @Sentry::Internal::Transport::SenderProcess::Frame::EXPORT_OK;
      my %frames = (
        CONFIG() => frame(CONFIG, '{}'),
        ENVELOPE() => frame(ENVELOPE, 'bytes'),
        FLUSH() => frame(FLUSH, 7),
        SESSIONS() => frame(SESSIONS, 'bytes'),
        READY() => frame(READY, 4242),
        DONE() => frame(DONE, 12),
        BATCHED() => frame(BATCHED, 12),
        FLUSHED() => frame(FLUSHED, 7),
        THROTTLED_FOR() => frame(THROTTLED_FOR, 59.5),
      );

      is_deeply [scalar @types, \%frames],
        [
          9,
          {
            C => "C\0\0\0\x02{}",
            E => "E\0\0\0\x05bytes",
            F => "F\0\0\0\x017",
            N => "N\0\0\0\x05bytes",
            R => "R\0\0\0\x044242",
            D => "D\0\0\0\x0212",
            B => "B\0\0\0\x0212",
            A => "A\0\0\0\x017",
            S => "S\0\0\0\x0459.5",
          },
        ];
    };

    it 'speaks the protocols it did' => sub {
      is_deeply [OLDEST_PROTOCOL, NEWEST_PROTOCOL], [0, 1];
    };

    it 'names the protocols of the worker in its configuration' => sub {
      is config_payload({ dsn => 'http://key@sentry.example/1' }),
        '{"dsn":"http://key@sentry.example/1","protocols":[0,1]}';
    };

    it 'tells the pid alone where the sender speaks the protocol before versions' => sub {
      is ready_payload(4242, 0, 0, 1), '4242';
    };

    it 'tells the protocol agreed on, and those it speaks' => sub {
      is ready_payload(4242, 1, 0, 1),
        '{"pid":4242,"protocol":1,"protocols":[0,1]}';
    };

    it 'tells the protocols it speaks where it declines' => sub {
      is ready_payload(4242, undef, 2, 3), '{"pid":4242,"protocols":[2,3]}';
    };
  };

  describe 'the protocol of a worker and its sender' => sub {
    # A worker before versions sends its configuration as is
    it 'is the one before versions for a worker that names none' => sub {
      is_deeply [parse_config('{"dsn":"x"}')], [{ dsn => 'x' }, [0, 0]];
    };

    it 'is read from the configuration, which keeps the rest' => sub {
      is_deeply [parse_config('{"dsn":"x","protocols":[0,1]}')],
        [{ dsn => 'x' }, [0, 1]];
    };

    it 'is the newest both speak' => sub {
      is_deeply
        [
          agreed_protocol([0, 1], [0, 0]),
          agreed_protocol([0, 1], [1, 3]),
          agreed_protocol([2, 3], [0, 5]),
        ],
        [0, 1, 3];
    };

    it 'is none where they share none' => sub {
      is_deeply
        [agreed_protocol([0, 1], [2, 2]), agreed_protocol([2, 3], [0, 1])],
        [undef, undef];
    };

    # E.g. of a later version
    it 'is none where the sender tells what it cannot read' => sub {
      is_deeply [map { parse_ready($_) } 'pid 4242', '[1]'], [{}, {}];
    };

    it 'leaves $@ of its caller as it was when it cannot read it' => sub {
      local $@ = "the caller's\n";
      parse_ready('pid 4242');
      is $@, "the caller's\n";
    };

    it 'is read back from what the sender tells' => sub {
      is_deeply
        [
          map { parse_ready(ready_payload(4242, @$_)) }
            [0, 0, 1],
            [1, 0, 1],
            [undef, 2, 3],
        ],
        [
          { pid => 4242, protocol => 0, protocols => [0, 0] },
          { pid => 4242, protocol => 1, protocols => [0, 1] },
          { pid => 4242, protocols => [2, 3] },
        ];
    };

    it 'tells why a sender declines, nothing where it agreed' => sub {
      is_deeply
        [
          map { declined_because($_) }
            { protocol => 1 },
            { protocol => 0 },
            { protocol => 2, protocols => [2, 3] },
            { protocols => [2, 3] },
            {},
        ],
        [
          undef,
          undef,
          ('The sender process speaks protocols 2 to 3, this process 0 to 1') x
            2,
          'The sender process speaks protocols unknown, this process 0 to 1',
        ];
    };
  };
  my ($mine, $theirs);
  before each => sub {
    socketpair $mine, $theirs, AF_UNIX, SOCK_STREAM, PF_UNSPEC or
      die "socketpair: $!";
  };

  describe 'read_frames' => sub {
    it 'takes the complete frames, keeping the rest for later' => sub {
      my $bytes = frame(DONE, 1) . frame(ENVELOPE, 'abc');
      syswrite $theirs, substr $bytes, 0, -2;
      my $buffer = '';
      my @first = read_frames($mine, \$buffer);
      syswrite $theirs, substr $bytes, -2;
      my @second = read_frames($mine, \$buffer);

      is_deeply [\@first, \@second, $buffer],
        [[READ_SOME, [DONE, 1]], [READ_SOME, [ENVELOPE, 'abc']], ''];
    };

    it 'reads nothing yet from a non-blocking socket without data' => sub {
      $mine->blocking(0);
      my $buffer = '';
      is_deeply [read_frames($mine, \$buffer)], [READ_NOTHING_YET];
    };

    it 'tells the other side ended, keeping a frame it cut off' => sub {
      syswrite $theirs, frame(DONE, 1) . substr frame(DONE, 2), 0, 3;
      close $theirs;
      my $buffer = '';
      my @read = (read_frames($mine, \$buffer), read_frames($mine, \$buffer));

      is_deeply [\@read, length $buffer], [[READ_SOME, [DONE, 1], READ_END], 3];
    };

    it 'tells it failed, with $! telling why' => sub {
      open my $directory, '<', File::Spec->rootdir or die "open: $!";
      my $buffer = '';
      my @read = read_frames($directory, \$buffer);

      is_deeply [\@read, !!$!{EISDIR}], [[READ_FAILED], !!1];
    };

    # A signal (e.g. CHLD, ALRM of the application) is no failure
    it 'reads again where a signal interrupted it' => sub {
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        Time::HiRes::sleep(0.3);
        syswrite $theirs, frame(DONE, 1);
        POSIX::_exit(0);
      }
      my $interrupted = 0;
      local $SIG{ALRM} = sub { $interrupted++ };
      Time::HiRes::ualarm(100_000);
      my $buffer = '';
      my @read = read_frames($mine, \$buffer);
      waitpid $pid, 0;

      is_deeply [\@read, $interrupted], [[READ_SOME, [DONE, 1]], 1];
    };
  };
};

runtests;
