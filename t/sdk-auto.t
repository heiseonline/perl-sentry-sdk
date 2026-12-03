use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Capture::Tiny qw(capture);
use Local::HttpServer;
use Mock::Sentry::Sender;
use POSIX ();
use Test::More;

# Scripts report without a code change: the SDK is initialized from the
# environment, an uncaught exception is sent before the process exits
sub run_script ($code) {
  my $server
    = Local::HttpServer->start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  local $ENV{SENTRY_DSN} = 'http://key@127.0.0.1:' . $server->port . '/1';
  local $ENV{SENTRY_ENVIRONMENT} = 'cron';

  my ($stdout, $stderr, $exit_code) = capture {
    system $^X, (map {"-I$_"} grep { !ref } @INC), '-MSentry::SDK::Auto', '-e',
      $code;
    $? >> 8;
  };
  my @events = map {
    my ($body) = /\r\n\r\n(.*)\z/s;
    my $event
      = Mock::Sentry::Sender::parse_envelope($body)->{items}[0]{payload};
    my $exception = $event->{exception}{values}[-1];
    {
      environment => $event->{environment},
      value       => $exception->{value},
      mechanism   => $exception->{mechanism}{type},
    }
  } $server->requests->@*;

  return [$exit_code, $stderr, \@events];
}

is_deeply run_script(q{die "failed\n"}),
  [
    255,
    "failed\n",
    [{
      environment => 'cron',
      value       => 'failed',
      mechanism   => 'auto.perl.uncaught_exception'
    }]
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
    [{
      environment => 'cron',
      value       => 'failed',
      mechanism   => 'auto.perl.uncaught_exception'
    }]
  ],
  'with a die handler of the script';

my ($exit_code, $stderr, $events) = run_script('use Does::Not::Exist;')->@*;
my $missing = qr/\ACan't locate Does\/Not\/Exist\.pm/;
is_deeply [
  $exit_code,
  map { [$_->{mechanism}, $_->{value} =~ $missing ? 1 : 0] } $events->@*
  ],
  [POSIX::ENOENT(), ['auto.perl.uncaught_exception', 1]],
  'compile error of the script: the missing module';

done_testing;
