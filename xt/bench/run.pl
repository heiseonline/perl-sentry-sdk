#!/usr/bin/env perl
use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use Bench::Cases qw(cases);
use Config qw(%Config);
use Getopt::Long qw(GetOptions);
use List::Util qw(max min);
use POSIX ();
use Time::HiRes qw(time);

my %option = (runs => 5, seconds => 0.5, startup => 15);
GetOptions(
  \%option,
  'runs=i',
  'seconds=f',
  'startup=i',
  'only=s',
  'list',
  'relative-inc',
  'help',
) or usage(2);
usage(0) if $option{help};

if ($option{list}) {
  printf "%-18s %-24s %s\n",
    $_->{name},
    join(q{,}, $_->{modes}->@*),
    $_->{title}
    for cases();
  exit;
}

my $root = "$FindBin::RealBin/../..";
my $only = defined $option{only} ? qr/$option{only}/ : qr/./;
my @chosen = grep { $_->{name} =~ $only } cases();

$ENV{BENCH_RELATIVE_INC} = 1 if $option{'relative-inc'};
print machine(),
  $option{'relative-inc'} ? ', SDK from a relative @INC' : q{},
  "\n";
startup() if 'startup' =~ $only;
run_case($_) for @chosen;

sub usage($status) {
  print <<"USAGE";
Overhead of the SDK on its hot paths, without network.

  perl xt/bench/run.pl [--runs 5] [--seconds 0.5] [--only REGEX] [--list]

Each case runs in a fresh process per mode and sample; the samples of the
modes alternate. Reported is the median of --runs samples of about
--seconds each, the overhead against the case's first mode, the spread
(max - min) / median of the samples, and the resident set size of the
process at the end.

  --runs N       samples per case and mode (default 5)
  --seconds S    timed seconds per sample (default 0.5)
  --startup N    runs of each startup command (default 15)
  --only REGEX   cases to run, by name; 'startup' for the startup cost
  --relative-inc load the SDK through a relative \@INC entry (perl -Ilib,
                 Carton), which makes paths in stack traces cost more
  --list         the cases and their modes
USAGE
  exit $status;
}

sub machine() {
  my $cpu =
    $^O eq 'darwin'
      ? `sysctl -n machdep.cpu.brand_string 2>/dev/null`
      : -r '/proc/cpuinfo'
        ? (`grep -m1 'model name' /proc/cpuinfo` =~ s/^.*?:\s*//r)
        : 'unknown CPU';
  chomp $cpu;
  return sprintf q(perl %s (%s), %s %s, %s),
    $^V,
    $Config{archname},
    (POSIX::uname())[0, 2],
    $cpu;
}

sub median(@values) {
  my @sorted = sort { $a <=> $b } @values;
  my $middle = int(@sorted / 2);
  return @sorted % 2
    ? $sorted[$middle]
    : ($sorted[$middle - 1] + $sorted[$middle]) / 2;
}

sub spread(@values) {
  my $median = median(@values) or return 0;
  return (max(@values) - min(@values)) / $median;
}

sub run_case($case) {
  my $modes = $case->{modes};
  my %samples;
  for (1 .. $option{runs}) {
    for my $mode ($modes->@*) {
      my $output =
        `$^X "$FindBin::RealBin/case.pl" $case->{name} $mode $option{seconds}`;
      die "$case->{name} $mode failed\n" if $? || $output !~ /^([\d.]+) (\d+)$/;
      push $samples{$mode}->@*, [$1, $2];
    }
  }

  print "\n$case->{title}\n";
  printf "  %-6s %12s %12s %8s %9s\n", qw(mode us/op overhead spread RSS);
  my $baseline = median(map { $_->[0] } $samples{$modes->[0]}->@*);
  for my $mode ($modes->@*) {
    my @times = map { $_->[0] } $samples{$mode}->@*;
    my $time = median(@times);
    printf "  %-6s %12.2f %12s %7.0f%% %6.1f MB\n",
      $mode,
      $time,
      $mode eq $modes->[0] ? q{} : sprintf('%+.2f', $time - $baseline),
      100 * spread(@times),
      median(map { $_->[1] } $samples{$mode}->@*) / 1024;
  }
  return;
}

# What loading and initializing cost a process that starts per request
# (CGI) or forks workers afterwards, and the memory each takes
sub startup() {
  my $init = sprintf q(Sentry::SDK->init({ dsn => '%s', transport => '%s' })),
    Bench::Cases::DSN,
    q(Bench::NullTransport);
  my $rss = q{; print `ps -o rss= -p $$`};
  my @commands = (
    ['perl -e 1' => [q{-e}, "1$rss"]],
    ['use Sentry::SDK' => [qw(-MSentry::SDK -e), "1$rss"]],
    ['+ init' => [qw(-MSentry::SDK -MBench::NullTransport -e), "$init$rss"]],
  );

  my %ms;
  my %kb;
  for (1 .. $option{startup}) {
    for my $command (@commands) {
      my ($label, $arguments) = $command->@*;
      my $start = time;
      open my $out,
        q{-|},
        $^X,
        "-I$root/lib",
        "-I$FindBin::RealBin/lib",
        $arguments->@* or die "$label: $!";
      my $output = do {
        local $/;
        <$out>;
      };
      close $out or die "$label failed\n";
      push $ms{$label}->@*, 1000 * (time - $start);
      push $kb{$label}->@*, $output =~ /(\d+)/;
    }
  }

  print "\nStartup (wall time of the whole process)\n";
  printf "  %-16s %10s %10s %9s\n", q{}, qw(ms overhead RSS);
  my $baseline = median($ms{$commands[0][0]}->@*);
  for my $label (map { $_->[0] } @commands) {
    my $ms = median($ms{$label}->@*);
    printf "  %-16s %10.1f %10s %6.1f MB\n",
      $label,
      $ms,
      $label eq $commands[0][0] ? q{} : sprintf('%+.1f', $ms - $baseline),
      median($kb{$label}->@*) / 1024;
  }
  return;
}
