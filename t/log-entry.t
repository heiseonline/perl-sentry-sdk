use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Sentry::LogEntry;

describe 'Sentry::LogEntry' => sub {
  it 'is the logentry of an event' => sub {
    my $entry = Sentry::LogEntry->new(
      template   => 'Cart %s has %d items',
      parameters => ['6f1c', 3]
    );

    is_deeply $entry->to_payload,
      {
        message   => 'Cart %s has %d items',
        params    => ['6f1c', 3],
        formatted => 'Cart 6f1c has 3 items',
      };
  };

  it 'keeps the parameters it was given' => sub {
    my @parameters = ('6f1c');
    my $entry      = Sentry::LogEntry->new(template => 'Cart %s',
      parameters => \@parameters);
    @parameters = ('changed');

    is_deeply [$entry->parameters, $entry->formatted],
      [['6f1c'], 'Cart 6f1c'];
  };

  it 'formats what does not fit without warning or dying' => sub {
    my @formatted;
    my $stderr = capture_stderr {
      @formatted = map {
        Sentry::LogEntry->new(template => $_->[0], parameters => $_->[1])
          ->formatted
        } ['%d ms', ['abc']], ['%s and %s', ['one']], ['%s', [1, 2]],
        ['%99999999999999999999d ms', [3]];
    };

    is_deeply [$stderr, \@formatted],
      ['', ['0 ms', 'one and ', '1', '%99999999999999999999d ms']];
  };
};

runtests;
