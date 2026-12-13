use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON qw(json_false);
use Sentry::Internal::Process ();
use Sentry::Internal::Unhandled;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;

my $Unhandled = 'Sentry::Internal::Unhandled';

sub error() {
  bless {}, 'My::Error';
}

# What capture_unhandled sent: the mechanism and whether a stack came along
sub sent($sentry) {
  return [
    map {
      my ($value) = $_->{exception}{values}->@*;
      { mechanism => $value->{mechanism}, stack => !!$value->{stacktrace} };
    } $sentry->events->@*,
  ];
}

describe 'Sentry::Internal::Unhandled' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  my $sentry;
  before each => sub { $sentry = Sentry::Test->start };
  after each => sub { Sentry::Test->stop };

  it 'captures with the mechanism, unhandled, once per isolation scope' => sub {
    my $error = error();
    my @ids;
    for (1 .. 2) {
      Sentry::Scope->with_isolation_scope(sub ($) {
        push @ids, map { defined } $Unhandled->capture($error, 'auto.test')
          for 1 .. 2;
      });
    }

    is_deeply [\@ids, sent($sentry)],
      [
        [!!1, !!0, !!1, !!0],
        [
          ({
            mechanism => { type => 'auto.test', handled => json_false },
            stack => !!1,
          }) x 2,
        ],
      ];
  };

  it 'leaves out what the application captured' => sub {
    my $error = error();
    Sentry::SDK->capture_exception($error);
    $sentry->clear;

    is_deeply [$Unhandled->capture($error, 'auto.test'), sent($sentry)],
      [undef, []];
  };

  # The program ends of it: rethrown out of a unit of work
  it 'counts captures in any scope, if told to' => sub {
    my $error = error();
    Sentry::Scope->with_isolation_scope(sub ($) {
      Sentry::SDK->capture_exception($error);
    });
    $sentry->clear;
    $Unhandled->capture($error, 'auto.test', reported_anywhere => !!1);
    my $anywhere = sent($sentry);
    $Unhandled->capture($error, 'auto.test');

    is_deeply [$anywhere, scalar $sentry->events->@*], [[], 1];
  };

  it 'leaves the stack of the capture out, if told to' => sub {
    $Unhandled->capture(
      "unknown throw\n",
      'auto.test',
      capture_site_stack => !!0,
    );
    $Unhandled->capture(error(), 'auto.test');

    is_deeply sent($sentry), [
      {
        mechanism => { type => 'auto.test', handled => json_false },
        stack => !!0,
      },
      {
        mechanism => { type => 'auto.test', handled => json_false },
        stack => !!1,
      },
    ];
  };

  it 'dies on an unknown option' => sub {
    ok !eval {
      $Unhandled->capture(error(), 'auto.test', anywhere => 1);
      1;
    };
  };
};

runtests;
