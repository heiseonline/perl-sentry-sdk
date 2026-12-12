use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Spec                                        ();
use POSIX                                             ();
use Sentry::Internal::Transport::SenderProcess::Frame qw(
  DONE
  ENVELOPE
  frame
  READ_END
  READ_FAILED
  READ_NOTHING_YET
  READ_SOME
  read_frames
);
use Socket      qw(AF_UNIX PF_UNSPEC SOCK_STREAM);
use Time::HiRes ();

# The messages between a worker and its sender process
describe 'Sentry::Internal::Transport::SenderProcess::Frame' => sub {
  my ($mine, $theirs);
  before each => sub {
    socketpair $mine, $theirs, AF_UNIX, SOCK_STREAM, PF_UNSPEC
      or die "socketpair: $!";
  };

  describe 'read_frames' => sub {
    it 'takes the complete frames, keeping the rest for later' => sub {
      my $bytes = frame(DONE, 1) . frame(ENVELOPE, 'abc');
      syswrite $theirs, substr $bytes, 0, -2;
      my $buffer = '';
      my @first  = read_frames($mine, \$buffer);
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
      my @read   = (read_frames($mine, \$buffer), read_frames($mine, \$buffer));

      is_deeply [\@read, length $buffer],
        [[READ_SOME, [DONE, 1], READ_END], 3];
    };

    it 'tells it failed, with $! telling why' => sub {
      open my $directory, '<', File::Spec->rootdir or die "open: $!";
      my $buffer = '';
      my @read   = read_frames($directory, \$buffer);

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
      my @read   = read_frames($mine, \$buffer);
      waitpid $pid, 0;

      is_deeply [\@read, $interrupted], [[READ_SOME, [DONE, 1]], 1];
    };
  };
};

runtests;
