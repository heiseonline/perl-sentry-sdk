use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Value qw(
  deep_copy described is_finite_number is_fraction is_number without_empty
);

it 'deep_copy()' => sub {
  my $object = bless {}, 'My::Thing';
  my $data = { list => [{ a => 1 }], object => $object };
  my $copy = deep_copy($data);
  $copy->{list}[0]{a} = 2;
  push $copy->{list}->@*, 3;

  is_deeply [$data, $copy, $copy->{object} == $object],
    [
      { list => [{ a => 1 }], object => $object },
      { list => [{ a => 2 }, 3], object => $object },
      !!1,
    ];
};

it 'described()' => sub {
  is_deeply
    [
      map { described($_) }
        undef,
        'x',
        0,
        bless({}, 'My::Thing'),
        [],
        {},
        \1,
        sub {},
    ],
    [
      'undef',
      "'x'",
      "'0'",
      'a My::Thing object',
      'an ARRAY reference',
      'a HASH reference',
      'a SCALAR reference',
      'a CODE reference',
    ];
};

it 'is_finite_number()' => sub {
  is_deeply
    [
      map { is_finite_number($_) ? 1 : 0 }
        0,
        -1.5,
        '42',
        '1e3',
        9 ** 9 ** 9,
        -9 ** 9 ** 9,
        'nan',
        'inf',
        'x',
        '',
        undef,
        [1],
    ],
    [1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0];
};

it 'is_fraction()' => sub {
  is_deeply
    [
      map { is_fraction($_) }
        0,
        1,
        0.5,
        '0.25',
        '1e-3',
        -0.1,
        1.000001,
        'nan',
        'inf',
        'x',
        '',
        undef,
        [0.5],
    ],
    [(!!1) x 5, (!!0) x 8];
};

it 'is_number() tells what JSON encoders write as number' => sub {
  my $used_as_string = 42;
  my $string = "$used_as_string";
  my $counted = '3';
  $counted += 0;
  is_deeply [map { is_number($_) } 42, 0.5, '42', $used_as_string, $counted],
    [!!1, !!1, !!0, !!0, !!1];
};

it 'without_empty()' => sub {
  is_deeply
    without_empty({
      zero => 0,
      empty => '',
      undef => undef,
      hash => {},
      array => [],
      filled => { a => undef },
      list => [undef],
    }),
    { zero => 0, empty => '', filled => { a => undef }, list => [undef] };
};

runtests;
