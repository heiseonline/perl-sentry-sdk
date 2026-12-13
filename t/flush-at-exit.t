use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Sentry::Test::Server;
use Test::More;

# The pending events of a process are sent when it exits normally, e.g. an
# application calling exit() in a CGI::Application teardown, or a prefork
# worker stopped gracefully
my $Application = <<'PERL';
use Sentry::SDK;
use Sentry::Internal::Transport::Queue;
Sentry::SDK->init({ dsn => $ARGV[0], shutdown_timeout => $ARGV[1] });
# Held until global destruction, i.e. after END blocks
our $hold = Sentry::Internal::Transport::Queue->hold;
Sentry::SDK->capture_message('at exit');
exit 0;
PERL

# A FastCGI worker whose events go to its sender process, before and after
# another init with the same options
my $Worker = <<'PERL';
use Sentry::SDK;
use Sentry::Internal::Runtime;
Sentry::Internal::Runtime->serves_requests('fastcgi');
my %options = (dsn => $ARGV[0], shutdown_timeout => $ARGV[1]);
Sentry::SDK->init({%options});
Sentry::SDK->capture_message('first');
Sentry::SDK->init({%options});
Sentry::SDK->capture_message('second');
exit 0;
PERL

sub run_application($shutdown_timeout, $application = $Application) {
  my $server = Sentry::Test::Server->start;

  # Without time to wait, nothing must depend on how fast Sentry answers
  $server->hold if !$shutdown_timeout;

  open my $child,
    '-|',
    $^X,
    (map { "-I$_" } grep { !ref } @INC),
    '-Mfeature=signatures',
    '-M-warnings=experimental::signatures',
    '-e',
    "open STDERR, '>&', STDOUT or die; $application",
    $server->dsn,
    $shutdown_timeout or die "Cannot run perl: $!";
  my $output = do {
    local $/ = undef;
    readline $child;
  };
  close $child;
  my $exit_code = $? >> 8;
  my @messages = $shutdown_timeout
    ? map { $_->{message} } $server->events->@*
    : ();

  return [$exit_code, $output, \@messages];
}

is_deeply run_application(2), [0, '', ['at exit']], 'sends held events at exit';

is_deeply run_application(0),
  [0, "[Sentry] WARNING: Not all events were sent before exit\n", []],
  'warns about events it could not send within shutdown_timeout';

is_deeply run_application(5, $Worker),
  [0, '', [qw(first second)]],
  'sends what a worker handed to its sender process at exit, quietly';

done_testing;
