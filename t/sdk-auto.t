use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(capture);
use POSIX ();
use Sentry::Test::Server;
use Test::More;

# Scripts report without a code change: the SDK is initialized from the
# environment, an uncaught exception is sent before the process exits
sub run_script($code) {
  my $server = Sentry::Test::Server->start;
  local $ENV{SENTRY_DSN} = $server->dsn;
  local $ENV{SENTRY_ENVIRONMENT} = 'cron';

  my ($stdout, $stderr, $exit_code) = capture {
    system $^X,
      (map { "-I$_" } grep { !ref } @INC),
      '-MSentry::SDK::Auto',
      '-e',
      $code;
    $? >> 8;
  };
  my @events = map {
    my $exception = thrown_exception($_);
    {
      environment => $_->{environment},
      value => $exception->{value},
      mechanism => $exception->{mechanism}{type},
    };
  } $server->events->@*;

  return [$exit_code, $stderr, \@events];
}

is_deeply run_script(q{die "failed\n"}),
  [
    255,
    "failed\n",
    [
      {
        environment => 'cron',
        value => 'failed',
        mechanism => 'auto.perl.uncaught_exception',
      },
    ],
  ],
  'uncaught exception';

# As CGI::Carp's fatalsToBrowser does while the script is compiled
is_deeply run_script(<<'PERL'),
BEGIN { $SIG{__DIE__} = sub { print STDERR "script's handler\n" } }
die "failed\n";
PERL
  [
    255,
    "script's handler\nfailed\n",
    [
      {
        environment => 'cron',
        value => 'failed',
        mechanism => 'auto.perl.uncaught_exception',
      },
    ],
  ],
  'with a die handler of the script';

my ($exit_code, $stderr, $events) = run_script('use Does::Not::Exist;')->@*;
my $missing = qr/\ACan't locate Does\/Not\/Exist\.pm/;
is_deeply
  [
    $exit_code,
    map { [$_->{mechanism}, !!($_->{value} =~ $missing)] } $events->@*,
  ],
  [POSIX::ENOENT(), ['auto.perl.uncaught_exception', !!1]],
  'compile error of the script: the missing module';

done_testing;
