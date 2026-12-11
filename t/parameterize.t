use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Parameterize qw(parameterize_segment parameterize_key);

it 'parameterize_segment() replaces what looks like an id or token' => sub {
  my @segments = (
    '12345',                                '3f9a1c2b',
    'de305d54-75b4-431b-adb2-eb6b9e546014', 'a1B2c3D4e5F6g7H8i9J0k',
    '3f9a1c2b.pdf',                         'release-notes-2024',
    'users',                                'v2',
    'abc123',                               'report.pdf',
  );
  is_deeply [map { parameterize_segment($_) } @segments],
    [
      '*',      '*', '*', '*', '*.pdf', 'release-notes-2024', 'users', 'v2',
      'abc123', 'report.pdf'
    ];
};

# Credentials of several parts, matrix parameters, Google style custom
# methods, lists of ids; a token split into short parts is one as a whole
it 'parameterize_segment() judges the parts of a segment one by one' => sub {
  my @segments = (
    '42:k3j4h5g6f7d8s9a0p1o2i3',
    'a1B2c3D4e5:F6g7H8i9J0kL',
    'cart;jsessionid=A1B2C3D4E5F6A7B8C9D0E1F2',
    'users;id=12345',
    'Qw3rTy7UiOp1AsDf5GhJkL:download',
    'gemini-1.5-pro:generateContent',
    'logs-2024.12.07,logs-2024.12.06',
    '1,2,3',
    'a1B2c3D4e5|F6g7H8i9J0kL',
    'de:en',
    'v1;v2',
    ':',
  );
  is_deeply [map { parameterize_segment($_) } @segments],
    [
      '*:*',                             '*',
      'cart;jsessionid=*',               'users;id=*',
      '*:download',                      'gemini-1.5-pro:generateContent',
      'logs-2024.12.07,logs-2024.12.06', '*,*,*',
      '*',                               'de:en',
      'v1;v2',                           ':',
    ];
};

# Perl's fat comma, as in keys built from hashes
it 'parameterize_segment() judges the parts around "=>"' => sub {
  is_deeply [
    map { parameterize_segment($_) } 'uid=>1234567890123456789',
    'id=>42,lang=>de', 'uid => 42', '=>'
    ],
    ['uid=>*', 'id=>*,lang=>de', 'uid => *', '=>'];
};

# Short random tokens switch between upper case, lower case and digits at
# about every second character, names once a word
it 'parameterize_segment() replaces short random tokens after a name' => sub {
  my @segments = (
    'Notify_xKpQmZrT',      'notify-7Gq2xLp9',
    'Notify_4w_Qz-r7',      'Notify_user_Hq5Vz8Lp3W',
    'session_3f9a1c2b4d5e', 'order-1234567890',
    'notify_Xk3pQ9zT.json', 'Abc-k3Jd9mZr2wQe7Lp5Vn8xY',
    'abcde_fghij_klmno_p1q.json',
  );
  is_deeply [map { parameterize_segment($_) } @segments],
    [
      'Notify_*',  'notify-*', 'Notify_*',      'Notify_user_*',
      'session_*', 'order-*',  'notify_*.json', '*',
      '*.json',
    ];
};

# Names of short words or with digits between letters switch as often as
# tokens do: on their own, a part needs the length of a long token
it 'parameterize_segment() keeps names' => sub {
  my @segments = (
    '_getIdByKey',          '-secp384r1',
    '_Xk3pQ9zT',            'getIdByKey',
    'IPv6Addr',             'secp384r1',
    'xKpQmZrT',             'Xk3pQ9zT.json',
    'Article',              'userName',
    'getUserById',          'HTMLParser',
    'IPv4Address',          'OAuth2Token',
    'pyQt5Widgets',         'MacBookAir',
    'S3Bucket',             'x86_64-linux-gnu',
    'utf-8',                'iso-8859-1',
    'de_DE',                'user_42',
    'Notify_handler',       'get_fresh_or_create',
    'build_id_from_cookie', 'release-notes-2024',
  );
  is_deeply [map { parameterize_segment($_) } @segments], \@segments;
};

# Names have few words: a token is looked for among the first pieces only
it 'parameterize_segment() takes linear time on long parts' => sub {
  my $long = join '_', ('word') x 10, 'xKpQmZrT';
  is_deeply [map { parameterize_segment($_) } $long, 'ab_' x 5000],
    [$long, 'ab_' x 5000];
};

it 'parameterize_segment() keeps the parts $keeps returns true for' => sub {
  is parameterize_segment('7,3f9a1c2b', sub ($part) { $part eq '7' }), '7,*';
};

# Personal data, also escaped; handles of social networks are no addresses
it 'parameterize_segment() replaces mail addresses' => sub {
  my @segments = (
    'jane@example.com',        'jane.doe+news%40mail.example.org',
    'to:Jane.Doe@Example.COM', 'jane@example.com.json',
    '@jane',                   'jane@localhost',
    'logo@2x.png',             'icon@1.5x.webp',
    'app.min@v2.js',           'pkg@1.2.3',
  );
  is_deeply [map { parameterize_segment($_) } @segments],
    [
      '*',             '*',              'to:*',        '*',
      '@jane',         'jane@localhost', 'logo@2x.png', 'icon@1.5x.webp',
      'app.min@v2.js', 'pkg@1.2.3',
    ];
};

it 'parameterize_key() keeps the separators' => sub {
  is_deeply [
    map { parameterize_key($_) } 'session:12345:cart',
    'users/42/avatar.png', 'plain', '', undef
    ],
    ['session:*:cart', 'users/*/avatar.png', 'plain', '', undef];
};

it 'parameterize_key() finds ids in keys holding JSON' => sub {
  is_deeply [
    map { parameterize_key($_) }
      'fetch["http:\/\/example.org\/articles\/3165902",{"ttl":3600}]',
    'page:{"id":42,"tags":["news","2024"]}',
    'outer:"[\"42\",\"news\"]"',
    'user:{"mail":"jane@example.org"}',
    'a//b/',
    '/a',
    '"x"',
    ],
    [
      'fetch["http:\/\/example.org\/articles\/*",{"ttl":*}]',
      'page:{"id":*,"tags":["news","*"]}',
      'outer:"[\"*\",\"news\"]"',
      'user:{"mail":"*"}',
      'a//b/',
      '/a',
      '"x"',
    ];
};

it 'parameterize_key() keeps keys with spaces and query strings as before' =>
  sub {
    is_deeply [
      map { parameterize_key($_) } 'top 10 items', 'search?q=a&page=7',
      'jane&doe@example.org'
    ],
    ['top 10 items', 'search?q=a&page=*', '*'];
  };

runtests;
