#!/usr/bin/env perl
# One sample of one case in one mode, in a fresh process; run.pl calls it.
#   perl xt/bench/case.pl CASE MODE [SECONDS]
# Prints the microseconds per operation and the resident set size in KiB
# after the timed loop.
#   perl xt/bench/case.pl --ops N CASE MODE
# Runs exactly N operations and prints nothing: instructions.pl counts
# what the process executes, which must not depend on the clock. The SDK's
# clock is frozen and moves on by OP_SECONDS per operation, so that its
# batches and rate limits act alike however fast the process runs.
# BENCH_SDK_LIB loads the SDK from another lib/, as instructions.pl does
# for each revision it compares.
use FindBin ();

# run.pl --relative-inc: the SDK loaded through a relative @INC entry, as
# with perl -Ilib, plackup -Ilib or Carton's -Ilocal/lib/perl5
BEGIN {
  chdir "$FindBin::RealBin/../.."
    or die "chdir: $!\n"
    if $ENV{BENCH_RELATIVE_INC};
}
use lib "$FindBin::RealBin/lib",
    $ENV{BENCH_SDK_LIB}      ? $ENV{BENCH_SDK_LIB}
  : $ENV{BENCH_RELATIVE_INC} ? 'lib'
  :                            "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use Bench::Cases qw(find_case);
use constant OP_SECONDS => 0.0001;
use Getopt::Long qw(GetOptions);
use List::Util   qw(any);
use Time::HiRes  qw(time);

# The environment must not configure the SDK behind the bench's back
delete $ENV{$_} for grep {/^SENTRY_/} keys %ENV;

# The SDK's API keeps $!, whose text perl looks up for any errno but 0:
# what setup left there (e.g. a module searched along @INC, which differs
# between revisions) must not count as the cost of an operation
sub clear_errno () {
  $! = 0;    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return;
}

my $usage = "usage: $0 CASE MODE [SECONDS] | $0 --ops N CASE MODE\n";
GetOptions(\my %option, 'ops=i') or die $usage;
die $usage if defined $option{ops} && $option{ops} < 1;
my ($name, $mode, $seconds) = @ARGV;
$seconds //= 0.5;
my $case = find_case($name // q{}) or die $usage;
any { $_ eq $mode } $case->{modes}->@*
  or die "$name has no mode $mode (@{ $case->{modes} })\n";

if (defined $option{ops}) {
  require Sentry::Test::Clock;
  my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
  my $op    = $case->{setup}->($mode);
  clear_errno();
  for (1 .. $option{ops}) {
    $op->();
    $clock->advance(OP_SECONDS);
  }
  exit;
}

my $op = $case->{setup}->($mode);
clear_errno();

# Warm-up, which also finds how many operations take about $seconds:
# caches, lazily loaded modules and first-request work are not timed
my $count = 1;
while (1) {
  my $start = time;
  $op->() for 1 .. $count;
  my $elapsed = time - $start;
  if ($elapsed >= 0.1) {
    $count = int($count * $seconds / $elapsed) || 1;
    last;
  }
  $count *= 2;
}

my $start = time;
$op->() for 1 .. $count;
my $elapsed = time - $start;

my ($rss) = `ps -o rss= -p $$` =~ /(\d+)/;
printf "%.3f %d\n", 1e6 * $elapsed / $count, $rss // 0;
