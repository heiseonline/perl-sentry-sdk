#!/usr/bin/env perl
use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use Bench::Cases qw(cases);
use File::Temp qw(tempdir);
use Getopt::Long qw(GetOptions);
use List::Util qw(max);
use POSIX ();

# How much more a revision may execute than its base per operation of any
# case and mode, in percent
use constant BUDGET_PERCENT => 1;

# The cases replace their root span every so many operations (see
# Bench::Cases): both runs must end as many of them per operation
use constant ROOT_SPAN_OPS => 100;

my %default = (ops => 200, budget => BUDGET_PERCENT, jobs => cpus());
my %option = %default;
GetOptions(\%option, 'ops=i', 'budget=f', 'jobs=i', 'only=s', 'help') or
  usage(2);
usage(0) if $option{help};
usage(2)
  if !@ARGV ||
    @ARGV > 2 ||
    $option{jobs} < 1 ||
    $option{ops} < ROOT_SPAN_OPS ||
    $option{ops} % ROOT_SPAN_OPS ||
    $option{budget} < 0;
my ($base, $head) = (@ARGV, 'HEAD');

my $root = "$FindBin::RealBin/../..";
my $only = defined $option{only} ? qr/$option{only}/ : qr/./;

# Without the SDK there is nothing to compare
my @measured;
for my $case (grep { $_->{name} =~ $only } cases()) {
  push @measured,
    map { "$case->{name}:$_" } grep { $_ ne 'bare' } $case->{modes}->@*;
}
die "no case matches $option{only}\n" if !@measured;

my %revision = (base => $base, head => $head);
my $work = tempdir(CLEANUP => 1);
my %lib = map { $_ => sdk_lib($_, $revision{$_}) } keys %revision;
my $logs = "$work/logs";
mkdir $logs or die "mkdir $logs: $!\n";

my %instructions = count_all();
exit report();

sub usage($status) {
  my $out = $status ? \*STDERR : \*STDOUT;
  print {$out} <<"USAGE";
Instructions per operation of the bench cases, BASE against HEAD.

  perl xt/bench/instructions.pl [options] BASE [HEAD]

BASE and HEAD are git revisions or directories with a lib/ of the SDK;
HEAD defaults to HEAD. The cases of this checkout run with the SDK of
each. Every case and mode but bare runs under Valgrind's Cachegrind twice,
with --ops and twice as many operations: the difference is the cost of
--ops operations without loading and the first operations. Fails when a
case costs more than --budget percent over BASE.

  --ops N        operations of the shorter run (default $default{ops}), a
                 multiple of @{[ROOT_SPAN_OPS]}, the operations of a root span
  --budget P     allowed increase in percent (default $default{budget})
  --jobs N       Valgrind processes at a time (default: the CPUs)
  --only REGEX   cases to run, by name
USAGE
  exit $status;
}

sub cpus() {
  my $count = `getconf _NPROCESSORS_ONLN 2>/dev/null` // q{};
  return $count =~ /^(\d+)/ ? $1 : 1;
}

# A copy below $work/base and $work/head, even of a directory: the paths
# of the SDK's files, which stack traces and log lines carry, are as long
# on both sides
sub sdk_lib($side, $revision) {
  my $directory = "$work/$side";
  mkdir $directory or die "mkdir $directory: $!\n";
  my $tar = "$directory/lib.tar";
  my @copy = -d "$revision/lib"
    ? ([qw(cp -R), "$revision/lib", $directory])
    : (
      [qw(git -C), $root, 'archive', "--output=$tar", $revision, 'lib'],
      [qw(tar -xf), $tar, '-C', $directory],
    );
  for my $command (@copy) {
    system($command->@*) == 0 or die "cannot copy lib/ of $revision\n";
  }
  return "$directory/lib";
}

# Instructions per operation of each side, case and mode; undef where the
# case failed
sub count_all() {
  my @lengths = ($option{ops}, 2 * $option{ops});
  my @runs;
  for my $side (sort keys %lib) {
    for my $name (@measured) {
      push @runs, map { { side => $side, name => $name, ops => $_ } } @lengths;
    }
  }

  my %refs;
  my %running;
  while (@runs || %running) {
    while (@runs && keys %running < $option{jobs}) {
      my $run = shift @runs;
      $running{start($run)} = $run;
    }
    my $pid = waitpid -1, 0;
    my $run = delete $running{$pid} or next;
    $refs{$run->{side}}{$run->{name}}{$run->{ops}} = finish($run, $?);
  }

  my %per_op;
  for my $side (keys %refs) {
    for my $name (@measured) {
      my ($short, $long) = $refs{$side}{$name}->@{@lengths};
      $per_op{$side}{$name} = ($long - $short) / $option{ops}
        if defined $short && defined $long;
    }
  }
  return %per_op;
}

sub log_file($run) {
  return "$logs/$run->{side}-$run->{name}-$run->{ops}.log";
}

sub start($run) {
  my ($case, $mode) = split /:/, $run->{name};
  my $pid = fork // die "fork: $!\n";
  return $pid if $pid;

  # Hash order and seed must not differ between the runs
  $ENV{PERL_HASH_SEED} = 0;
  $ENV{PERL_PERTURB_KEYS} = 0;
  $ENV{BENCH_SDK_LIB} = $lib{$run->{side}};
  open STDOUT, '>', '/dev/null' or POSIX::_exit(2);
  open STDERR, '>', log_file($run) or POSIX::_exit(2);
  exec
    qw(
      valgrind --tool=cachegrind --cache-sim=no --cachegrind-out-file=/dev/null
    ),
    $^X,
    "$FindBin::RealBin/case.pl",
    '--ops',
    $run->{ops},
    $case,
    $mode or print STDERR "valgrind: $!\n";

  # Not die: no END blocks or destructors of the parent in the child
  POSIX::_exit(2);
}

sub finish($run, $status) {
  my $log = do {
    my $file = log_file($run);
    open my $in, '<', $file or die "open $file: $!\n";
    local $/;
    <$in>;
  };
  if (!$status && $log =~ /I\s+refs:\s+([\d,]+)/) {
    return $1 =~ tr/,//dr;
  }
  warn "$run->{side} $run->{name} --ops $run->{ops} failed:\n",
    grep { !/^==\d+==/ } split /^/, $log;
  return undef;
}

sub report() {
  my $width = max map { length } 'instructions/op', @measured;
  my $column = max 14, map { length } $base, $head;
  my $row = "%-${width}s %${column}s %${column}s %9s%s\n";
  printf $row, 'instructions/op', $base, $head, 'change', q{};

  my ($over, $failed, $unbased) = (0, 0, 0);
  for my $name (@measured) {
    my ($old, $new) = map { $instructions{$_}{$name} } qw(base head);
    my $percent =
      defined $old && defined $new ? 100 * ($new - $old) / $old : undef;
    my $is_over = defined $percent && $percent > $option{budget};
    $over++ if $is_over;
    $failed++ if !defined $new;
    $unbased++ if defined $new && !defined $old;
    printf $row,
      $name,
      map({ defined ? commify(int) : q{-} } $old, $new),
      !defined $new
        ? 'failed'
        : !defined $percent
          ? 'no base'
          : sprintf('%+.2f %%', $percent),
      $is_over ? '  over budget' : q{};
  }
  printf "\n%d of %d over the budget of +%s %%\n",
    $over,
    scalar @measured,
    $option{budget}
    if $over;

  # A case the base revision cannot run yet is not a failure, but must not
  # pass unnoticed either
  printf "\n%d of %d not measured with %s, see the errors above\n",
    $unbased,
    scalar @measured,
    $base
    if $unbased;
  return $over || $failed ? 1 : 0;
}

sub commify($number) {
  return scalar reverse(reverse($number) =~ s/(\d{3})(?=\d)/$1,/gr);
}
