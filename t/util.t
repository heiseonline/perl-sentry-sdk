use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LinearTime qw(linear_ok);
use Sentry::JSON      qw(encode_json);
use Sentry::Util      qw(
  truncate trim merge signal_handler
);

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
