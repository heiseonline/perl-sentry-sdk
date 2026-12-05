use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture               qw(stderr_of);
use Local::Mock                  qw(stub);
use Sentry::Integration::Patcher ();
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Transport::Memory;

{

  package My::Jobs;

  sub outer ($class, @args) { return (My::Jobs->inner(@args), 'outer') }
  sub inner ($class, @args) { return wantarray ? @args : scalar @args }
  sub fails ($class)        { die "failed\n" }
  sub strip { $_[1] =~ s/\A\s+// }
}

my @FUNCTIONS = (
  { qualified_name => 'My::Jobs::outer', op => 'job' },
  { qualified_name => 'My::Jobs::inner' },
  { qualified_name => 'My::Jobs::fails', description => 'failing job' },
  { qualified_name => 'Lazy::Module::hello' },
  { qualified_name => 'My::Jobs::strip' },
);

sub init (@functions) {
  Sentry::SDK->init({
    transport            => Sentry::Transport::Memory->new,
    traces_sample_rate   => 1,
    default_integrations => 0,
    functions_to_trace   => \@functions,
  });
  return;
}

# [op, description, origin, status, children] of each span
sub tree ($span) {
  return [map { [$_->op, $_->description, $_->origin, $_->status, tree($_)] }
      $span->spans->@*];
}

sub in_transaction ($code) {
  my $transaction = Sentry::SDK->start_transaction({ name => 'job' });
  Sentry::SDK->with_scope(sub ($scope) {
    $scope->set_span($transaction);
    $code->();
  });
  return $transaction;
}

describe 'functions_to_trace' => sub {
  after all => sub {
    Sentry::Integration::Patcher::restore_all();
  };

  before each => sub {
    init(@FUNCTIONS);
  };

  it 'records nested spans, in the caller context' => sub {
    my @results;
    my $transaction = in_transaction(sub {
      push @results, [My::Jobs->outer(1, 2)], scalar My::Jobs->inner(1, 2);
    });

    is_deeply [\@results, tree($transaction)],
      [
        [[1, 2, 'outer'], 2],
        [
          [
            'job', 'My::Jobs::outer', 'manual', undef,
            [['function', 'My::Jobs::inner', 'manual', undef, []]]
          ],
          ['function', 'My::Jobs::inner', 'manual', undef, []],
        ]
      ];
  };

  it 'lets functions change their arguments, as without the SDK' => sub {
    my @texts = ('  outside', '  inside');
    My::Jobs->strip($texts[0]);
    in_transaction(sub { My::Jobs->strip($texts[1]) });

    is_deeply \@texts, ['outside', 'inside'];
  };

  it 'passes exceptions through and marks the span' => sub {
    my $error;
    my $transaction = in_transaction(sub {
      eval { My::Jobs->fails; 1 } or $error = $@;
    });

    is_deeply [$error, tree($transaction)],
      [
        "failed\n",
        [['function', 'failing job', 'manual', 'internal_error', []]]
      ];
  };

  it 'records nothing outside of transactions' => sub {
    is_deeply [My::Jobs->outer(3), Sentry::SDK->get_current_span],
      [3, 'outer', undef];
  };

  it 'wraps functions of modules loaded later' => sub {
    require Lazy::Module;
    my $transaction = in_transaction(sub { Lazy::Module->hello });

    is_deeply tree($transaction),
      [['function', 'Lazy::Module::hello', 'manual', undef, []]];
  };

  it 'waits for a module with one callback, however often init runs' => sub {

    # The callback never runs: no other test may name Later::Module
    my @modules;
    stub('Sentry::Integration::Patcher',
      'when_loaded', sub ($module, $cb) { push @modules, $module });
    init({ qualified_name => 'Later::Module::run' }) for 1 .. 3;

    is_deeply \@modules, ['Later::Module'];
  };

  it 'stops tracing with a client without the option' => sub {
    init();
    my $transaction = in_transaction(sub { My::Jobs->inner(1) });

    is_deeply tree($transaction), [];
  };

  it 'warns once about names that are no function' => sub {
    my $stderr = stderr_of {
      init({ qualified_name => 'My::Jobs::gone' }) for 1 .. 2;
    };

    is $stderr,
      "[Sentry] WARNING: functions_to_trace: My::Jobs::gone is no function\n";
  };
};

runtests;
