use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Test::More;

# Sending the pending events at exit must not change the exit status of the
# process, which cron, systemd or CI go by
my $Init = <<'PERL';
use File::Spec;
use Sentry::SDK;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Queue;
Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
Sentry::SDK->capture_message('at exit');
our $hold = Sentry::Internal::Transport::Queue->hold;    # released at exit
PERL

sub exit_status ($code) {
  system $^X, (map {"-I$_"} grep { !ref } @INC), '-e',
    "open STDERR, '>', File::Spec->devnull or die; $Init; $code";
  return $? >> 8;
}

is exit_status('exit 0'),                0,        'normal exit';
is exit_status('exit 3'),                3,        'exit with a status';
is exit_status('$! = 0; die "oops\n"'),  255,      'uncaught exception';
is exit_status('$! = 5; die "oops\n"'),  5,        'uncaught exception with $!';
is exit_status('$hold = undef; exit 4'), 4,        'released before exit';
is exit_status('END { $hold = undef } exit 6'), 6, 'released in an END block';
is exit_status(<<'PERL'),                       5, 'failing flush';
no warnings 'redefine';
*Sentry::Client::flush = sub { die "flush failed\n" };
exit 5;
PERL

done_testing;
