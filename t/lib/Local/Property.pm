package Local::Property;
use Sentry::Internal::Base;

use Data::Dumper ();
use Exporter qw(import);
use Test::More ();

our @EXPORT_OK = qw(characters dumped for_all same);

# Property-based tests: a property holds for every case a generator makes
# of random choices, as QuickCheck checks it. One test per property; a
# failure shows the seed that reproduces it and the case, shrunk to the
# smallest that still fails. Shrinking works on the generator's choices, as
# Hypothesis does: fewer and smaller choices make a smaller case, and the
# generator makes it, so that it is a case the generator can make (a
# secret stays a secret, a DSN a DSN).
#
#   for_all 'truncate() never returns more characters than asked for',
#     sub ($random) { ($random->string, $random->between(1, 20)) },
#     sub ($string, $max) { length truncate($string, $max) <= $max };
#
# The property returns whether it holds, or dies with what is wrong.
#
# Each run takes a new seed, so that CI tries new cases each time: the
# PROPERTY_SEED and PROPERTY_RUNS a failure shows run its cases again,
# PROPERTY_RUNS=<n> alone runs more cases than the default for a deeper
# search.

# Cases per property, for prove to stay fast
use constant _DEFAULT_RUNS => 200;

# Smaller choices tried in shrinking a failing case, each a run
use constant _MAX_SHRINK_TRIES => 2000;

# How big cases get (lengths of strings and lists, depth of structures):
# from small to this size, as small failures are easier to read
use constant MAX_SIZE => 30;

sub for_all($name, $generator, $property) {
  my $runs = $ENV{PROPERTY_RUNS} // _DEFAULT_RUNS;
  my $seed = $ENV{PROPERTY_SEED} // int rand 2 ** 31;
  my $seeds = Local::Property::Random->new($seed);

  for my $run (1 .. $runs) {
    my $size = 1 + int(MAX_SIZE *$run / $runs);
    my $random = Local::Property::Random->new($seeds->below(2 ** 31), $size);
    my @case = $generator->($random);
    my $failure = _failure($property, @case) // next;

    my ($shrunk, $shrunk_failure) = _shrunk(
      $generator,
      $property,
      $random->choices,
      $size,
      [\@case, $failure],
    );
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    Test::More::ok(!!0, $name);
    Test::More::diag(
      "Run $run of $runs failed; PROPERTY_SEED=$seed",
      " PROPERTY_RUNS=$runs repeats it.\nSmallest failing case:\n",
      dumped($shrunk),
      $shrunk_failure,
    );
    return !!0;
  }
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  return Test::More::ok(!!1, $name);
}

# Whether two structures are the same, as Data::Dumper shows them (strings
# and numbers alike, objects by class and content); dies with both if not
sub same($got, $expected, $what = 'got') {
  my ($dumped, $dumped_expected) = map { dumped($_) } $got, $expected;
  return !!1 if $dumped eq $dumped_expected;
  die "$what:\n$dumped" . "expected:\n$dumped_expected";
}

# What is wrong with the case, undef if the property holds
sub _failure($property, @case) {
  my $holds;
  my $ok = eval {
    $holds = $property->(@case);
    1;
  };
  return $ok ? ($holds ? undef : "The property does not hold.\n") : "$@";
}

# The case and failure of the smallest choices that still fail: of the
# failing ones, chunks are removed and single choices made smaller, as long
# as one of these fails
sub _shrunk($generator, $property, $choices, $size, $failing) {
  my $tries = 0;
  CANDIDATE: while ($tries < _MAX_SHRINK_TRIES) {
    for my $smaller (_smaller_choices($choices)) {
      last CANDIDATE if ++$tries > _MAX_SHRINK_TRIES;
      my $random = Local::Property::Random->replaying($smaller, $size);
      my @case = $generator->($random);
      my $failure = _failure($property, @case) // next;
      ($choices, $failing) = ($random->choices, [\@case, $failure]);
      next CANDIDATE;
    }
    last;
  }
  return @$failing;
}

# Fewer choices first (chunks of half, a quarter ... one removed), then
# each made 0 or halved
sub _smaller_choices($choices) {
  my $length = @$choices;
  my @smaller;
  for (my $chunk = $length; $chunk >= 1; $chunk = int($chunk / 2)) { ## no critic (ControlStructures::ProhibitCStyleForLoops)
    for (my $start = 0; $start + $chunk <= $length; $start += $chunk) { ## no critic (ControlStructures::ProhibitCStyleForLoops)
      push @smaller, [
        @$choices[grep { $_ < $start || $_ >= $start + $chunk } 0 ..
          $length - 1],
      ];
    }
  }
  for my $index (grep { $choices->[$_] } 0 .. $length - 1) {
    for my $value (0, int($choices->[$index] / 2)) {
      next if $value == $choices->[$index];
      my @copy = @$choices;
      $copy[$index] = $value;
      push @smaller, \@copy;
    }
  }
  return @smaller;
}

# The characters of text, bytes taken as UTF-8 if they are (as perl reads
# it), as the SDK takes them; with Perl's UTF-8 flag, as Data::Dumper
# shows characters alike only with it
sub characters($string) {
  my $characters = $string;
  utf8::decode($characters) if !utf8::is_utf8($characters);
  utf8::upgrade($characters);
  return $characters;
}

# The value as Data::Dumper shows it, keys sorted, characters escaped
sub dumped($value) {
  local $Data::Dumper::Sortkeys = 1;
  local $Data::Dumper::Useqq = 1;
  local $Data::Dumper::Indent = 1;
  local $Data::Dumper::Terse = 1;
  return Data::Dumper::Dumper($value);
}

# The source of a property's cases: random choices of a seeded generator
# of its own, so that what the code under test draws from rand does not
# change them. $size bounds lengths and depths.
package Local::Property::Random;
use Sentry::Internal::Base;

use List::Util qw(min);

# xorshift32: small, portable, good enough to pick cases
use constant _MASK => 0xffff_ffff;

sub new($class, $seed, $size = Local::Property::MAX_SIZE) {
  return bless {
    state => ($seed & _MASK) || 1,
    size => $size,
    choices => [],
  }, $class;
}

# Makes the choices given, in order, then 0s: for shrinking
sub replaying($class, $choices, $size) {
  return bless {
    replayed => [@$choices],
    size => $size,
    choices => [],
  }, $class;
}

sub size($self) {
  return $self->{size};
}

# The choices made, the results of below
sub choices($self) {
  return [$self->{choices}->@*];
}

# An integer from 0 to $max - 1. All choices come from here.
sub below($self, $max) {
  my $choice = $self->{replayed}
    ? min(shift($self->{replayed}->@*) // 0, $max - 1)
    : $self->_next_random($max);
  push $self->{choices}->@*, $choice;
  return $choice;
}

sub _next_random($self, $max) {
  my $x = $self->{state};
  $x ^= ($x << 13) & _MASK;
  $x ^= $x >> 17;
  $x ^= ($x << 5) & _MASK;
  $self->{state} = $x;
  return int($x / (_MASK + 1) * $max);
}

sub between($self, $min, $max) {
  return $min + $self->below($max - $min + 1);
}

# True with the probability $p; false for the choice 0, the smallest
sub chance($self, $p) {
  return $self->below(1_000_000) >= (1 - $p) * 1_000_000;
}

sub pick($self, @items) {
  return $items[$self->below(scalar @items)];
}

# A value of one of the generators, each a code reference getting $self
sub one_of($self, @generators) {
  return $self->pick(@generators)->($self);
}

# Up to $max (the size by default) values of $generator
sub list($self, $generator, $max = $self->size) {
  return map { $generator->($self) } 1 .. $self->below($max + 1);
}

# Up to $max characters of $alphabet, ranges of code points ([first,
# last]); printable ASCII by default
sub string($self, $alphabet = undef, $max = $self->size) {
  my @ranges = !defined $alphabet ? ([0x20, 0x7e]) : $alphabet->@*;
  return join '',
    map {
      my ($first, $last) = @{$self->pick(@ranges)};
      chr $self->between($first, $last);
    } 1 .. $self->below($max + 1);
}

use constant {
  _ASCII => [0x20, 0x7e],
  _CONTROL => [0x00, 0x1f],
  _LATIN1 => [0x80, 0xff],
  _BMP => [0x100, 0x2fff],
  _ASTRAL => [0x1f300, 0x1f6ff],
};

# Text as the SDK gets it: ASCII, bytes (UTF-8 or not, as from CGI
# parameters and DBI), characters, control characters
sub text($self, $max = $self->size) {
  return $self->one_of(
    sub ($r) { $r->string([_ASCII], $max) },
    sub ($r) { $r->string([_ASCII, _CONTROL], $max) },
    sub ($r) { $r->string([_ASCII, _LATIN1], $max) },
    sub ($r) { $r->string([_ASCII, _LATIN1, _BMP, _ASTRAL], $max) },
    sub ($r) {
      my $bytes = $r->string([_ASCII, _LATIN1, _BMP, _ASTRAL], $max);
      utf8::encode($bytes);
      $bytes;
    },
    sub ($r) {
      my $upgraded = $r->string([_ASCII, _LATIN1], $max);
      utf8::upgrade($upgraded);
      $upgraded;
    },
  );
}

# A number, a string that looks like one, or one JSON has no number for
sub number($self) {
  return $self->one_of(
    sub ($r) { $r->between(-1000, 1000) },
    sub ($r) { ($r->below(2 ** 31) - 2 ** 30) * 1000.5 },
    sub ($r) {
      $r->pick(
        0.1,
        -0.0,
        1e300,
        -1e-300,
        2 ** 53 + 1,
        18_446_744_073_709_551_615,
        9 ** 9 ** 9,
        -9 ** 9 ** 9,
        - sin(9 ** 9 ** 9),
      );
    },
    sub ($r) {
      $r->pick(
        '0',
        '1',
        '-1',
        '1.50',
        '1e3',
        '0x10',
        ' 12 ',
        'inf',
        'nan',
        '1e999',
        '00',
      );
    },
  );
}

# Any Perl data an application may hand over: plain values, structures,
# objects, references of every kind, ties and cycles. Up to $depth levels.
sub perl_data($self, $depth = 4) {
  my $value = $self->_perl_value($depth);
  return $value if !ref $value || !$self->chance(0.2);

  # A cycle: a container inside refers back to the whole
  my @containers = _containers($value, {});
  my $container = $self->pick(@containers) // return $value;
  ref $container eq 'HASH'
    ? ($container->{cycle} = $value)
    : push @$container, $value;
  return $value;
}

sub _perl_value($self, $depth) {
  my @plain = (
    sub ($) { undef },
    sub ($r) { $r->number },
    sub ($r) { $r->text },
    sub ($r) { $r->text },
  );
  return $self->one_of(@plain) if $depth <= 0;

  my $child = sub ($r) { $r->_perl_value($depth - 1) };
  return $self->one_of(
    @plain,
    @plain,
    sub ($r) { [$r->list($child, 5)] },
    sub ($r) { +{ map { ($r->text(8) => $child->($r)) } 1 .. $r->below(6) } },
    sub ($r) { Local::Property::Data::odd($r, $child) },
  );
}

# The unblessed, untied, unlocked hashes and arrays in $value, in an order of their
# own (not the process's hash order), so that a seed repeats a case
sub _containers($value, $seen) {
  my $type = ref $value or return ();
  return ()
    if Scalar::Util::blessed($value) ||
      $seen->{Scalar::Util::refaddr($value)}++;
  return ($value, map { _containers($_, $seen) } @$value)
    if $type eq 'ARRAY' && !tied @$value;
  return ($value, map { _containers($value->{$_}, $seen) } sort keys %$value)
    if $type eq 'HASH' && !tied %$value && !Hash::Util::hashref_locked($value);
  return ();
}

# The odd kinds of Perl data, and classes for them
package Local::Property::Data;
use Sentry::Internal::Base;

use Hash::Util ();
use JSON::PP ();
use Scalar::Util qw(dualvar);
use Tie::Array ();
use Tie::Hash ();

sub odd($random, $child) {
  return $random->one_of(
    sub ($) { *STDERR },
    sub ($) { \*STDERR },
    sub ($) { sub { 1 } },
    sub ($) { qr/x/ },
    sub ($r) { \($r->pick(1, 0, '', 'yes')) },
    sub ($r) { \$child->($r) },
    sub ($r) { $r->chance(0.5) ? JSON::PP::true : JSON::PP::false },
    sub ($r) { dualvar($r->between(0, 9), $r->text(5)) },
    sub ($r) { bless { value => $child->($r) }, 'Local::Property::Plain' },
    sub ($r) { bless [$child->($r)], 'Local::Property::Plain' },
    sub ($r) { Local::Property::ToJson->new($child->($r)) },
    sub ($r) { Local::Property::ToJson->new(undef, 'dies') },
    sub ($r) { Local::Property::ToJson->new(undef, 'self') },
    sub ($r) { Local::Property::Stringifies->new($r->text) },
    sub ($r) { Local::Property::Stringifies->new(undef) },
    sub ($r) { Hash::Util::lock_hashref({ key => $child->($r) }) },
    sub ($r) {
      tie my %hash, 'Tie::StdHash';
      %hash = (key => $child->($r));
      \%hash;
    },
    sub ($r) {
      tie my @array, 'Tie::StdArray';
      @array = ($child->($r));
      \@array;
    },
  );
}

package Local::Property::Plain;

# TO_JSON returns data, dies or returns the object itself
package Local::Property::ToJson;
use Sentry::Internal::Base;

sub new($class, $data, $behaviour = 'data') {
  return bless { data => $data, behaviour => $behaviour }, $class;
}

sub TO_JSON($self) {
  die "TO_JSON failed\n" if $self->{behaviour} eq 'dies';
  return $self->{behaviour} eq 'self' ? $self : $self->{data};
}

# Stringifies to its text, or dies without
package Local::Property::Stringifies;
use Sentry::Internal::Base;

use overload '""' => sub ($self, @) {
  $self->{text} // die "Stringification failed\n";
},
  fallback => 1;

sub new($class, $text) {
  return bless { text => $text }, $class;
}

1;
