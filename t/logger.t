use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(capture stderr_of);
use Local::Mock    qw(stub);
use Sentry::Internal::Logger;
use Sentry::Internal::Clock;

sub printed_contexts ($sentry_debug, @contexts) {
  local $ENV{SENTRY_DEBUG} = $sentry_debug;
  my $logger = Sentry::Internal::Logger->new;
  return [grep { $logger->_should_print($_) } @contexts];
}

describe 'Sentry::Internal::Logger' => sub {
  describe 'SENTRY_DEBUG' => sub {
    it 'enables all contexts with 1 or *' => sub {
      is_deeply [
        printed_contexts('1', qw(Sentry Tracing)),
        printed_contexts('*', qw(Sentry Tracing))
        ],
        [[qw(Sentry Tracing)], [qw(Sentry Tracing)]];
    };

    it 'matches substrings and comma separated lists' => sub {
      is_deeply printed_contexts(
        'Transport,Tracing', qw(Sentry::Transport::Http Tracing Sentry)
        ),
        [qw(Sentry::Transport::Http Tracing)];
    };

    it 'treats regex metacharacters literally' => sub {
      is_deeply printed_contexts('Sentry(', 'Sentry(', 'Sentry'), ['Sentry('];
    };

    it 'prints nothing when unset or 0' => sub {
      is_deeply [printed_contexts(undef, 'Sentry'),
        printed_contexts('0', 'Sentry')],
        [[], []];
    };

    # As sentry-python reads SENTRY_DEBUG; "true" is no context name
    it 'takes the flag words of sentry-python' => sub {
      is_deeply [map { printed_contexts($_, qw(Sentry Tracing)) }
          qw(true YES on t y false No OFF f n)],
        [([qw(Sentry Tracing)]) x 5, ([]) x 5];
    };

    it 'ignores empty list entries' => sub {
      is_deeply printed_contexts(',Tracing', 'Sentry', 'Tracing'),
        ['Tracing'];
    };

    it 'ignores the generic DEBUG variable' => sub {
      local $ENV{DEBUG} = '*';
      is_deeply printed_contexts(undef, 'Sentry'), [];
    };
  };

  it 'prints to STDERR only' => sub {
    local $ENV{SENTRY_DEBUG} = 1;
    my ($stdout, $stderr)
      = capture { Sentry::Internal::Logger->new->log('hi', 'Ctx') };

    is_deeply [$stdout, $stderr], ['', "[Ctx] hi\n"];
  };

  describe 'warn() and error()' => sub {
    my ($logger, $now);

    before each => sub {
      $now    = 1000;
      $logger = Sentry::Internal::Logger->new(active_contexts => []);
    };

    # The system's monotonic clock: a test's frozen one does not count
    before each => sub {
      stub('Sentry::Internal::Clock', 'system_monotonic', sub () {$now});
    };

    it 'print to STDERR without SENTRY_DEBUG' => sub {
      my ($stdout, $stderr) = capture {
        $logger->warn('careful', 'Ctx');
        $logger->error("broken\n");
      };

      is_deeply [$stdout, $stderr],
        ['', "[Ctx] WARNING: careful\n[Sentry] ERROR: broken\n"];
    };

    it 'print a repeated message at most once a minute' => sub {
      my $stderr = stderr_of {
        $logger->error('down');
        $logger->error('other');
        $now += 59;
        $logger->error('down');
        $now += 2;
        $logger->error('down');
      };

      is $stderr,
        "[Sentry] ERROR: down\n[Sentry] ERROR: other\n[Sentry] ERROR: down\n";
    };

    it 'forget expired messages' => sub {
      stderr_of { $logger->error("message $_") for 1 .. 100 };
      $now += 61;
      stderr_of { $logger->error('new') };

      is_deeply [keys $logger->_last_reported->%*], ['[Sentry] ERROR: new'];
    };

    it 'print every repetition while debugging' => sub {
      $logger->set_debug(1);
      my $stderr = stderr_of { $logger->warn('again') for 1 .. 2 };

      is $stderr, "[Sentry] WARNING: again\n" x 2;
    };
  };

  # Where a module lives is no concern of SENTRY_DEBUG or of the reader
  it 'names the contexts of internal modules without Internal::' => sub {
    local $ENV{SENTRY_DEBUG} = 'Sentry::Transport::*';
    my $logger = Sentry::Internal::Logger->new;
    my $stderr = stderr_of {
      $logger->log('sent', 'Sentry::Internal::Transport::Protocol');
      $logger->warn('slow', 'Sentry::Internal::Transport::Protocol');
      $logger->log('ignored', 'Sentry::Internal::Clock');
    };

    is $stderr, "[Sentry::Transport::Protocol] sent\n"
      . "[Sentry::Transport::Protocol] WARNING: slow\n";
  };

  it 'log() prints nothing without SENTRY_DEBUG' => sub {
    my $stderr = stderr_of {
      Sentry::Internal::Logger->new(active_contexts => [])->log('hi')
    };

    is $stderr, '';
  };

  it 'set_debug() activates all contexts, none, or those of SENTRY_DEBUG' =>
    sub {
      local $ENV{SENTRY_DEBUG} = 'Tracing';
      my $logger = Sentry::Internal::Logger->new(active_contexts => ['Other']);
      my @contexts = map { $logger->set_debug($_); $logger->active_contexts } 1,
      0, undef;

      is_deeply \@contexts, [['*'], [], ['Tracing']];
    };
};

runtests;
