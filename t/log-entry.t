use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::LogEntry;

describe 'Sentry::LogEntry' => sub {
  it 'is the logentry of an event' => sub {
    my $entry = Sentry::LogEntry->new(
      template => 'Cart %s has %d items',
      parameters => ['6f1c', 3],
    );

    is_deeply $entry->to_payload, {
      message => 'Cart %s has %d items',
      params => ['6f1c', 3],
      formatted => 'Cart 6f1c has 3 items',
    };
  };

  it 'keeps the parameters it was given' => sub {
    my @parameters = ('6f1c');
    my $entry = Sentry::LogEntry->new(
      template => 'Cart %s',
      parameters => \@parameters,
    );
    @parameters = ('changed');

    is_deeply [$entry->parameters, $entry->formatted], [['6f1c'], 'Cart 6f1c'];
  };

  it 'formats what does not fit without warning or dying' => sub {
    my @formatted;
    my $stderr = stderr_of {
      @formatted = map {
        Sentry::LogEntry->new(
          template => $_->[0],
          parameters => $_->[1],
        )->formatted
      } ['%d ms', ['abc']],
        ['%s and %s', ['one']],
        ['%s', [1, 2]],
        ['%99999999999999999999d ms', [3]];
    };

    is_deeply [$stderr, \@formatted],
      ['', ['0 ms', 'one and ', '1', '%99999999999999999999d ms']];
  };

  # Templates may come from elsewhere (logs of a library, a translation):
  # sprintf would allocate 2 GB for %2000000000s, or for %*s and 2000000000,
  # and the width of a vector directive per character of its parameter
  it 'formats templates of widths and precisions up to 1024 only' => sub {
    my @formatted = map {
      Sentry::LogEntry->new(
        template => $_->[0],
        parameters => $_->[1],
      )->formatted
    } ['%1024s|', ['x']],
      ['%-01024d|', [7]],
      ['%.1024f', [1]],
      ['%1$1024s %1$.3s %%5000s', ['abcd']],
      ['%vd', ["\x01\x02"]],
      ['%v2d', ["\x01" x 100_000]],
      ['%1025s', ['x']],
      ['%.100000f', [1]],
      ['%v5000d', ["\x01"]],
      ['%*s', [100_000, 'x']],
      ['%.*f', [100_000, 1]],
      ['%-2$*1$s', [100_000, 'x']],
      ['%*vd', [':', '1.2']];

    is_deeply \@formatted, [
      (' ' x 1023) . 'x|',
      '7' . (' ' x 1023) . '|',
      '1.' . ('0' x 1024),
      (' ' x 1020) . 'abcd abc %5000s',
      '1.2',
      '%v2d',
      '%1025s',
      '%.100000f',
      '%v5000d',
      '%*s',
      '%.*f',
      '%-2$*1$s',
      '%*vd',
    ];
  };

  # Perl's \d matches them, sprintf does not
  it 'formats templates with digits of other scripts without warning' => sub {
    my $template = "%\x{661}\x{662}s";
    my $formatted;
    my $stderr = stderr_of {
      $formatted = Sentry::LogEntry->new(template => $template, parameters => [
        'x',
      ])->formatted;
    };

    is_deeply [$stderr, $formatted], ['', $template];
  };
};

runtests;
