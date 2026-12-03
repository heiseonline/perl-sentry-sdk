use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Local::HttpServer;
use Mock::Sentry::Sender;
use Test::More;

# The pending events of a process are sent when it exits normally, e.g. an
# application calling exit() in a CGI::Application teardown, or a prefork
# worker stopped gracefully
my $Application = <<'PERL';
use Sentry::SDK;
use Sentry::Transport::Queue;
Sentry::SDK->init({ dsn => $ARGV[0], shutdown_timeout => $ARGV[1] });
# Held until global destruction, i.e. after END blocks
our $hold = Sentry::Transport::Queue->hold;
Sentry::SDK->capture_message('at exit');
exit 0;
PERL

sub run_application ($shutdown_timeout) {
  my $server
    = Local::HttpServer->start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  my $dsn = 'http://key@127.0.0.1:' . $server->port . '/1';

  open my $child, '-|', $^X, (map {"-I$_"} grep { !ref } @INC),
    '-Mfeature=signatures', '-M-warnings=experimental::signatures', '-e',
    "open STDERR, '>&', STDOUT or die; $Application", $dsn, $shutdown_timeout
    or die "Cannot run perl: $!";
  my $output = do { local $/ = undef; readline $child };
  close $child;
  my $exit_code = $? >> 8;
  $server->stop if !$shutdown_timeout;
  my @messages = map {
    my ($body) = /\r\n\r\n(.*)\z/s;
    Mock::Sentry::Sender::parse_envelope($body)->{items}[0]{payload}{message}
  } $shutdown_timeout ? $server->requests->@* : ();

  return [$exit_code, $output, \@messages];
}

is_deeply run_application(2), [0, '', ['at exit']], 'sends held events at exit';

is_deeply run_application(0),
  [0, "[Sentry] WARNING: Not all events were sent before exit\n", []],
  'warns about events it could not send within shutdown_timeout';

done_testing;
