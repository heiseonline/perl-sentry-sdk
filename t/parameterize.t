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

it 'parameterize_key() keeps the separators' => sub {
  is_deeply [
    map { parameterize_key($_) } 'session:12345:cart',
    'users/42/avatar.png', 'plain', '', undef
    ],
    ['session:*:cart', 'users/*/avatar.png', 'plain', '', undef];
};

runtests;
