use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Signal qw(signal_handler);

it 'signal_handler()' => sub {
  my $code = sub { };

  # The handler itself under the name, not a stub calling it: the result is
  # compared by identity
  no warnings 'once';
  local *main::named_handler = $code;

  is_deeply [
    map { signal_handler($_) } undef,
    '', 'DEFAULT', 'IGNORE', $code, 'main::named_handler',
    'main::no_such_handler'
    ],
    [undef, undef, undef, undef, $code, $code, undef];
};

runtests;
