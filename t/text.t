use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON qw(encode_json);
use Sentry::Internal::Text qw(base_name truncate trim);

it 'truncate()' => sub {
  is_deeply
    [
      map { truncate(@$_) }
        ['abcdef', 5],
        ['abcdef', 6],
        ['abcdef', 2],
        ['abcdef', 0],
        [undef, 2],
    ],
    ['ab...', 'abcdef', 'ab', 'abcdef', undef];
};

# Cutting the bytes of a character would make the rest look like Latin-1
# (see Sentry::Internal::JSON)
it 'truncate() counts the characters of UTF-8 bytes' => sub {
  is_deeply
    [
      map { truncate($_, 5) }
        "\xc3\xa4\xc3\xb6\xc3\xbc\xc3\x9f\xc3\xa4\xc3\xb6",
        "\xe4\xf6\xfc\xdf\xe4\xf6",
    ],
    ["\x{e4}\x{f6}...", "\xe4\xf6..."];
};

# Cut off, the invalid part would no longer tell Latin-1 from UTF-8
it 'truncate() keeps Latin-1 bytes Latin-1' => sub {
  my $cut = truncate("\xc3\xa4\xc3\xb6\xff\xff\xff\xff", 5);

  is encode_json([$cut]), qq{["\xc3\x83\xc2\xa4..."]};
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

it 'base_name()' => sub {
  is_deeply
    [
      map { base_name($_) }
        '/srv/a.zip',
        'C:\\Temp\\b.txt',
        'dir/',
        'c',
        '/',
        '',
        undef,
        "x/\nnew line",
    ],
    ['a.zip', 'b.txt', 'dir', 'c', undef, undef, undef, "\nnew line"];
};

runtests;
