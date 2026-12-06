use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(stderr_of);
use Test::More;
use Sentry::Internal::Hook qw(call_hook);

subtest 'returns what the hook returns for the data and hint' => sub {
  my @called = call_hook(
    before_send => sub ($event, $hint) {
      return { $event->%*, $hint->%* };
    },
    { level => 'error' },
    { tag   => 1 }
  );

  is_deeply \@called, [{ level => 'error', tag => 1 }, !!0];
};

subtest 'calls the hook in scalar context' => sub {
  my @called = call_hook(before_send => sub ($, $) { (1, 2, 3) }, {}, {});

  is_deeply \@called, [3, !!0];
};

subtest 'tells and logs that the hook died, naming what is dropped' => sub {
  my @called;
  my $stderr = stderr_of {
    push @called,
      [call_hook(before_send => sub ($, $) { die "oops\n" }, {}, {})];
    push @called,
      [call_hook(before_send_log => sub ($, $) { die "oops\n" }, {}, {}, 'it')];
  };

  is_deeply [\@called, $stderr],
    [
      [[undef, !!1], [undef, !!1]],
      "[Sentry] ERROR: before_send failed, dropping the event: oops\n"
      . "[Sentry] ERROR: before_send_log failed, dropping it: oops\n"
    ];
};

done_testing;
