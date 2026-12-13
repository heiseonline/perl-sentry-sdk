package Local::LinearWork;
use Sentry::Internal::Base;

use Carp qw(croak);
use Exporter qw(import);
use File::Spec ();
use File::Temp ();
use Test::More ();

our @EXPORT_OK = qw(linear_ok load_sdk regex_work);

# Whether code does work linear in the size of its input, as a test: the
# input grown by _GROWTH must not take more than _MAX_RATIO times the work.
# Linear code does about 4 times the work, quadratic code (e.g. a
# backtracking regex) about 16 times.
#
# The work is counted, not timed, so that neither the speed nor the load of
# the machine matters: the steps of the regex engine, as its debugging
# engine reports them (one per step, and each repetition a quantifier tries
# at once). Backtracking regexes are what makes parsing code superlinear;
# loops in Perl code are not counted.
#
# The debugging engine reports only on regexes compiled under `use re`.
# Loading this module makes the SDK's modules load that way, so it comes
# before any of them, and in a test file of its own: every match of the SDK
# writes to STDERR, which is muted except while counting. Hence load_sdk
# loads the modules, in a BEGIN block, and the code given to linear_ok also
# makes the objects it needs.

use constant { _GROWTH => 4, _MAX_RATIO => 8 };

# Runs code with STDERR, which the debugging engine writes to, in a file
sub _stderr_to($path, $code) {
  open my $saved, '>&', \*STDERR or croak "Cannot dup STDERR: $!";
  open STDERR, '>', $path or croak "Cannot redirect STDERR: $!";
  my $ok = eval {
    $code->();
    1;
  };
  my $error = $@;
  open STDERR, '>&', $saved or croak "Cannot restore STDERR: $!";
  die $error if !$ok;
  return;
}

sub _mute($code) {
  return _stderr_to(File::Spec->devnull, $code);
}

BEGIN {
  croak 'Load Local::LinearWork before the SDK'
    if grep { m{\ASentry/(?!Internal/(?:Base|Boolean)\.pm)} } keys %INC;

  unshift @INC, sub ($hook, $file) {
    return if $file !~ m{\ASentry/};
    for my $dir (grep { !ref } @INC) {
      my $path = "$dir/$file";
      next if !-f $path;
      open my $fh, '<', $path or croak "Cannot read $path: $!";
      my $prefix = qq{use re qw(Debug EXECUTE);\n#line 1 "$path"\n};
      return (\$prefix, $fh);
    }
    return;
  };
}

# Loads modules of the SDK, without what their own matches report
sub load_sdk(@modules) {
  _mute(sub { require (s{::}{/}gr . '.pm') for @modules });
  return;
}

# The steps the regex engine takes for code
sub regex_work($code) {
  my $log = File::Temp->new;
  _stderr_to($log->filename, $code);

  open my $in, '<', $log->filename or croak "Cannot read the log: $!";
  my $work = 0;
  while (my $line = <$in>) {
    $work += $line =~ /can match (\d+) times/ ? $1 + 1 : 1;
  }
  return $work;
}

# $code_for->($size) returns the code to count for an input of that size,
# which the test makes beforehand: its making is not counted. Each code runs
# once uncounted, so that what runs only the first time (loading modules,
# filling caches) does not count either.
sub linear_ok($code_for, $size, $name = 'does linear work') {
  my ($small, $large);
  _mute(sub {
    ($small, $large) = map { $code_for->($_) } $size, _GROWTH *$size;
    $small->();
    $large->();
  });

  my ($small_work, $large_work) = map { regex_work($_) } $small, $large;
  my $ratio = $large_work / ($small_work || 1);

  local $Test::Builder::Level = $Test::Builder::Level + 1;
  return Test::More::ok($ratio < _MAX_RATIO, $name) || Test::More::diag(
    sprintf '%d times the input took %.1f times the work (%d steps, then %d)',
      _GROWTH,
      $ratio,
      $small_work,
      $large_work,
  );
}

1;
