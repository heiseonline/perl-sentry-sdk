use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Mock               qw(stub);
use POSIX                     ();
use Sentry::Internal::Process ();
use Sentry::Internal::Random  qw(random random_bytes);

sub hex_of ($bytes) {
  return unpack 'H*', $bytes;
}

it 'random_bytes()' => sub {
  my @bytes = map { random_bytes($_) } 16, 16, 3;

  is_deeply [map {length} @bytes], [16, 16, 3];
  isnt $bytes[0], $bytes[1];
};

it 'random_bytes() is independent of rand()' => sub {
  my @bytes = map { srand 42; hex_of(random_bytes(16)) } 1 .. 2;

  isnt $bytes[0], $bytes[1];
};

# Daemonizing closes the descriptors a process inherited, whose numbers
# then go to other files
it 'reads /dev/urandom again once its descriptor is another file' =>
  { skip => -c '/dev/zero' ? undef : 'no /dev/zero' } => sub {
    random_bytes(1);
    my $urandom = (stat '/dev/urandom')[6];
    my @descriptors
    = grep { ((POSIX::fstat($_))[6] // -1) == $urandom } 3 .. 255;
    open my $zero, '<', '/dev/zero' or die "/dev/zero: $!";
    POSIX::dup2(fileno $zero, $_) // die "dup2: $!" for @descriptors;

    is_deeply [scalar @descriptors > 0, random_bytes(16) ne "\0" x 16],
    [!!1, !!1];
  };

it 'reads /dev/urandom again once its descriptor is closed' => sub {
  random_bytes(1);
  my $urandom = (stat '/dev/urandom')[6];
  POSIX::close($_)
    for grep { ((POSIX::fstat($_))[6] // -1) == $urandom } 3 .. 255;

  is length random_bytes(16), 16;
};

it 'random_bytes() falls back to rand() without /dev/urandom' => sub {
  stub('Sentry::Internal::Random', '_urandom_bytes', sub (@) {undef});

  my @bytes = map { srand 42; hex_of(random_bytes(8)) } 1 .. 2;

  is_deeply [length $bytes[0], $bytes[0] eq $bytes[1]], [16, !!1];
};

sub in_child ($cb) {
  pipe my $reader, my $writer or die $!;
  my $pid = fork // die $!;
  if (!$pid) {
    close $reader;
    print {$writer} $cb->();
    close $writer;
    require POSIX;
    POSIX::_exit(0);
  }
  close $writer;
  my $result = <$reader>;
  waitpid $pid, 0;
  return $result;
}

it 'random() and random_bytes() differ between forked processes' => sub {
  random();
  my @child = split / /,
    in_child(sub { join ' ', random(), hex_of(random_bytes(16)) });

  isnt $child[0], random();
  isnt $child[1], hex_of(random_bytes(16));
};

# The child's first call notices the fork: its reseed must survive
it 'differs in a forked child whose first call is reset_for_tests' => sub {
  srand 7;
  my $child = in_child(sub {
    Sentry::Internal::Process->reset_for_tests;
    random();
  });

  isnt $child, random();
};

it 'random() keeps an srand() of the application' => sub {
  my $lib
    = $INC{'Sentry/Internal/Random.pm'} =~ s{/Sentry/Internal/Random\.pm\z}{}r;
  my $code = q{
    srand 42;
    my $expected = rand;
    srand 42;
    print random() == $expected ? 'kept' : 'reseeded';
  };

  # A fresh process: random() has not been called there yet
  open my $perl, '-|', $^X, "-I$lib", '-MSentry::Internal::Random=random',
    '-e', $code
    or die $!;

  is do { local $/; <$perl> }, 'kept';
};

runtests;
