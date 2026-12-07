use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Value
  qw(described is_finite_number is_number without_empty);

it 'described()' => sub {
  is_deeply [
    map { described($_) } undef,
    'x',    0,  bless({}, 'My::Thing'),
    [], {}, \1, sub { }
    ],
    [
      'undef',
      "'x'",
      "'0'",
      'a My::Thing object',
      'an ARRAY reference',
      'a HASH reference',
      'a SCALAR reference',
      'a CODE reference'
    ];
};

it 'is_finite_number()' => sub {
  is_deeply [
    map { is_finite_number($_) ? 1 : 0 } 0,
    -1.5, '42', '1e3', 9**9**9, -9**9**9, 'nan', 'inf', 'x', '', undef, [1]
    ],
    [1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0];
};

it 'is_number() tells what JSON encoders write as number' => sub {
  my $used_as_string = 42;
  my $string         = "$used_as_string";
  my $counted        = '3';
  $counted += 0;
  is_deeply [map { is_number($_) } 42, 0.5, '42', $used_as_string, $counted],
    [!!1, !!1, !!0, !!0, !!1];
};

it 'without_empty()' => sub {
  is_deeply without_empty({
    zero   => 0,
    empty  => '',
    undef  => undef,
    hash   => {},
    array  => [],
    filled => { a => undef },
    list   => [undef],
    }),
    { zero => 0, empty => '', filled => { a => undef }, list => [undef] };
};

runtests;
