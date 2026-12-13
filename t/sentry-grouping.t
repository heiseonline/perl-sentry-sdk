use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Grouping;

sub frame($line, %fields) {
  return {
    in_app => 1,
    filename => 'app.pl',
    function => 'main::__ANON__',
    lineno => $line,
    context_line => "line $line",
    %fields,
  };
}

sub exception(@frames) {
  return { type => 'Error', stacktrace => { frames => \@frames } };
}

sub context_lines($event) {
  return [Sentry::Internal::Grouping->context_lines($event)];
}

describe 'Sentry::Internal::Grouping' => sub {
  describe 'context_lines' => sub {
    it 'takes the lines of the frames of the application' => sub {
      is_deeply
        context_lines({
          exception => {
            values => [exception(frame(1), frame(2, in_app => 0), frame(3))],
          },
        }),
        ['line 1', 'line 3'];
    };

    it 'takes the lines of all frames without any of the application' => sub {
      is_deeply
        context_lines({
          exception => {
            values => [exception(map { frame($_, in_app => 0) } 1, 2)],
          },
        }),
        ['line 1', 'line 2'];
    };

    it 'takes the lines of all exceptions of a chain' => sub {
      is_deeply
        context_lines({
          exception => {
            values => [
              exception(frame(1, in_app => 0)),
              exception(frame(2)),
              exception(frame(3)),
            ],
          },
        }),
        ['line 2', 'line 3'];
    };

    it 'collapses whitespace' => sub {
      is_deeply
        context_lines({
          exception => {
            values => [exception(frame(1, context_line => "\t  die  'x' ;  "))],
          },
        }),
        [q{die 'x' ;}];
    };

    # As get_contextline_component does
    it 'leaves out lines longer than 120 characters and empty ones' => sub {
      is_deeply
        context_lines({
          exception => {
            values => [
              exception(
                frame(1, context_line => 'x' x 121),
                frame(2, context_line => 'y' x 120),
                frame(3, context_line => '   '),
                frame(4, context_line => undef),
              ),
            ],
          },
        }),
        ['y' x 120];
    };

    it 'leaves out frames repeating the one before (recursion)' => sub {
      is_deeply
        context_lines({
          exception => {
            values => [exception(frame(1), frame(1), frame(2), frame(1))],
          },
        }),
        ['line 1', 'line 2', 'line 1'];
    };

    it 'takes the stack trace of the current thread of a message' => sub {
      my %thread = (stacktrace => { frames => [frame(1)] });
      is_deeply
        [
          map { context_lines({ threads => { values => $_ } }) }
            [
              { %thread, current => 1 },
              { stacktrace => { frames => [frame(2)] } },
            ],
            [\%thread],
            [{ %thread, crashed => 1 }, { %thread, crashed => 1 }],
        ],
        [['line 1'], ['line 1'], []];
    };

    it 'takes the stack trace of the event' => sub {
      is_deeply context_lines({ stacktrace => { frames => [frame(1)] } }), [
        'line 1',
      ];
    };

    it 'returns nothing for events without frames' => sub {
      is_deeply
        [
          map { context_lines($_) }
            { message => 'x' },
            { exception => { values => [{ type => 'Error' }] } },
            { exception => { values => 'junk' }, threads => [undef] },
        ],
        [[], [], []];
    };
  };
};

runtests;
