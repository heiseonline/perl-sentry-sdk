#!/usr/bin/env perl
# One sample of one case in one mode, in a fresh process; run.pl calls it.
#   perl xt/bench/case.pl CASE MODE [SECONDS]
# Prints the microseconds per operation and the resident set size in KiB
# after the timed loop.
use FindBin ();

# run.pl --relative-inc: the SDK loaded through a relative @INC entry, as
# with perl -Ilib, plackup -Ilib or Carton's -Ilocal/lib/perl5
BEGIN {
  chdir "$FindBin::RealBin/../.."
    or die "chdir: $!\n"
    if $ENV{BENCH_RELATIVE_INC};
}
use lib "$FindBin::RealBin/lib",
  $ENV{BENCH_RELATIVE_INC} ? 'lib' : "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use Bench::Cases qw(find_case);
use List::Util   qw(any);
use Time::HiRes  qw(time);

# The environment must not configure the SDK behind the bench's back
delete $ENV{$_} for grep {/^SENTRY_/} keys %ENV;

my ($name, $mode, $seconds) = @ARGV;
$seconds //= 0.5;
my $case = find_case($name // q{}) or die "usage: $0 CASE MODE [SECONDS]\n";
any { $_ eq $mode } $case->{modes}->@*
  or die "$name has no mode $mode (@{ $case->{modes} })\n";

my $op = $case->{setup}->($mode);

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
