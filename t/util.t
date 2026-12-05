use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LinearTime qw(linear_ok);
use Local::Mock       qw(stub);
use Sentry::JSON      qw(encode_json);
use Sentry::Util      qw(
  uuid4 truncate trim merge random random_hex signal_handler
);

it 'uuid4()' => sub {
  my @ids = map { uuid4() } 1 .. 2;

  is_deeply [map { !!/\A[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}\z/ } @ids],
    [!!1, !!1];
  isnt $ids[0], $ids[1];
};

it 'random_hex()' => sub {
  my @ids = map { random_hex($_, 'span_id') } 16, 16, 3;

  is_deeply [map { /\A[0-9a-f]+\z/ ? length : 0 } @ids], [16, 16, 3];
  isnt $ids[0], $ids[1];
};

it 'ids are independent of rand()' => sub {
  my @ids = map { srand 42; [uuid4(), random_hex(16, 'span_id')] } 1 .. 2;

  isnt "@{ $ids[0] }", "@{ $ids[1] }";
};

it 'a replaced or closed /dev/urandom handle is reopened'   =>
  { skip => -c '/dev/urandom' ? undef : 'no /dev/urandom' } => sub {
    open my $urandom, '<', '/dev/urandom' or die $!;
    open my $null,    '<', '/dev/null'    or die $!;
    my $device = (stat $urandom)[6];
    my @valid = map { !!Sentry::Util::_is_device($_, $device) } $urandom, $null;
    close $urandom;

    is_deeply [@valid, !!Sentry::Util::_is_device($urandom, $device)],
    [!!1, !!0, !!0];
  };

it 'ids fall back to rand() without /dev/urandom' => sub {
  stub('Sentry::Util', '_urandom_bytes', sub (@) {undef});

  my @ids = map { srand 42; random_hex(16, 'span_id') } 1 .. 2;

  is_deeply [!!($ids[0] =~ /\A[0-9a-f]{16}\z/), $ids[0] eq $ids[1]],
    [!!1, !!1];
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

it 'random() and random_hex() differ between forked processes' => sub {
  random();
  my @child = split / /,
    in_child(sub { join ' ', random(), random_hex(32, 'span_id') });

  isnt $child[0], random();
  isnt $child[1], random_hex(32, 'span_id');
};

it 'random() keeps an srand() of the application' => sub {
  my $lib  = $INC{'Sentry/Util.pm'} =~ s{/Sentry/Util\.pm\z}{}r;
  my $code = q{
    srand 42;
    my $expected = rand;
    srand 42;
    print random() == $expected ? 'kept' : 'reseeded';
  };

  # A fresh process: random() has not been called there yet
  open my $perl, '-|', $^X, "-I$lib", '-MSentry::Util=random', '-e', $code
    or die $!;

  is do { local $/; <$perl> }, 'kept';
};

it 'truncate()' => sub {
  is_deeply [
    map { truncate(@$_) } ['abcdef', 5],
    ['abcdef', 6],
    ['abcdef', 2],
    ['abcdef', 0],
    [undef,    2]
    ],
    ['ab...', 'abcdef', 'ab', 'abcdef', undef];
};

# Cutting the bytes of a character would make the rest look like Latin-1
# (see Sentry::JSON)
it 'truncate() counts the characters of UTF-8 bytes' => sub {
  is_deeply [
    map { truncate($_, 5) }
      "\xc3\xa4\xc3\xb6\xc3\xbc\xc3\x9f\xc3\xa4\xc3\xb6",
    "\xe4\xf6\xfc\xdf\xe4\xf6"
    ],
    ["\x{e4}\x{f6}...", "\xe4\xf6..."];
};

it 'truncate() keeps numbers' => sub {
  my @numbers = (1234567890, 0.123456789);
  is encode_json([map { truncate($_, 5) } @numbers]),
    '[1234567890,0.123456789]';
};

it 'trim()' => sub {
  is_deeply [map { trim($_) } " \t a b \n", 'a', " \n ", ''],
    ['a b', 'a', '', ''];
};

it 'trim() takes linear time on inner spaces' => sub {
  linear_ok(
    sub ($size) {
      my $string = ' x' . (' ' x $size) . 'y ';
      sub { trim($string) }
    },
    4096
  );
};

it 'merge()' => sub {
  my %target = (a => 'a');
  my %source = (b => {}, c => {});
  merge(\%target, \%source, 'b');
  is_deeply(\%target, { a => 'a', b => {} });
};

it 'signal_handler()' => sub {
  my $code = sub { };

  # The handler itself under the name, not a stub calling it: the result is
  # compared by identity
  no warnings 'once';
  local *main::named_handler = $code;

  is_deeply [
    map { signal_handler($_) } undef,
    '', 'DEFAULT', 'IGNORE', $code, 'main::named_handler',
    'main::no_such_handler'
    ],
    [undef, undef, undef, undef, $code, $code, undef];
};

runtests;
