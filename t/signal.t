use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Signal qw(is_skipped_running signal_handler);

it 'signal_handler()' => sub {
  my $code = sub {};

  # The handler itself under the name, not a stub calling it: the result is
  # compared by identity
  no warnings 'once';
  local *main::named_handler = $code;

  is_deeply
    [
      map { signal_handler($_) }
        undef,
        '',
        'DEFAULT',
        'IGNORE',
        $code,
        'main::named_handler',
        'main::no_such_handler',
    ],
    [undef, undef, undef, undef, $code, $code, undef];
};

# What perl does with a handler called directly that dies: before 5.42 it
# skips it as it runs, from 5.42 on it calls it once more
it 'is_skipped_running()' => sub {
  my @running;
  my $calls = 0;
  my $handler;
  $handler = sub (@) {
    push @running, is_skipped_running($handler);
    CORE::die "probe\n" if !$calls++;
  };
  local $SIG{__DIE__} = $handler;
  eval { $handler->() };

  # Called directly, it predicts whether perl called it again
  is_deeply [is_skipped_running($handler), $running[0]], [!!0, $calls == 1];
};

runtests;
