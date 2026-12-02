# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Capture::Tiny qw(capture capture_stderr);
use Sentry::Logger;

sub printed_contexts ($sentry_debug, @contexts) {
  local $ENV{SENTRY_DEBUG} = $sentry_debug;
  my $logger = Sentry::Logger->new;
  return [grep { $logger->_should_print($_) } @contexts];
}

describe 'Sentry::Logger' => sub {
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
    my ($stdout, $stderr) = capture { Sentry::Logger->new->log('hi', 'Ctx') };

    is_deeply [$stdout, $stderr], ['', "[Ctx] hi\n"];
  };

  describe 'warn() and error()' => sub {
    my $logger;
    my $now;

    before each => sub {
      $now    = 1000;
      $logger = Sentry::Logger->new(active_contexts => []);
    };

    around {
      no warnings 'redefine';
      local *Time::HiRes::time = sub {$now};
      yield;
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
      my $stderr = capture_stderr {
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
      capture_stderr { $logger->error("message $_") for 1 .. 100 };
      $now += 61;
      capture_stderr { $logger->error('new') };

      is_deeply [keys $logger->_last_reported->%*], ['[Sentry] ERROR: new'];
    };

    it 'print every repetition while debugging' => sub {
      $logger->enable;
      my $stderr = capture_stderr { $logger->warn('again') for 1 .. 2 };

      is $stderr, "[Sentry] WARNING: again\n" x 2;
    };
  };

  it 'log() prints nothing without SENTRY_DEBUG' => sub {
    my $stderr
      = capture_stderr { Sentry::Logger->new(active_contexts => [])->log('hi') };

    is $stderr, '';
  };

  it 'enable() activates all contexts' => sub {
    local $ENV{SENTRY_DEBUG};
    my $logger = Sentry::Logger->new;
    $logger->enable;

    is_deeply $logger->active_contexts, ['*'];
  };
};

runtests;
