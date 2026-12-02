use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Capture::Tiny 'capture';
use Sentry::Logger;
use Test::Spec;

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

  it 'enable() activates all contexts' => sub {
    local $ENV{SENTRY_DEBUG};
    my $logger = Sentry::Logger->new;
    $logger->enable;

    is_deeply $logger->active_contexts, ['*'];
  };
};

runtests;
