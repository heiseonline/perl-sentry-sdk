use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use JSON::PP     ();
use Local::Match qw(is_matching anything of_type number integer uuid hex_id
  timestamp iso_timestamp string_matching bag);
use Test2::API qw(intercept);

# The comparison of whole objects with matchers (Local::Match)

# Whether is_matching passed, and the path and values it reported if not
sub outcome ($got, $expected) {
  my $events = intercept { is_matching($got, $expected) };
  my ($ok) = grep { $_->isa('Test2::Event::Ok') } @$events;
  my @diag
    = map { $_->message } grep { $_->isa('Test2::Event::Diag') } @$events;
  my ($difference) = grep {/Structures begin differing/} @diag;
  return [!!$ok->pass, $difference // ()];
}

sub differing ($path, $got, $expected) {
  return [!!0,
        "    Structures begin differing at:\n"
      . "         \$got$path = $got\n"
      . "    \$expected$path = $expected"];
}

my $Event_id = 'a' x 32;

describe 'is_matching' => sub {
  it_each 'matches %s' => [
    ['equal structures',    { a => [1, 'x', undef] }, { a => [1, 'x', undef] }],
    ['anything defined',    0,                        anything()],
    ['a reference by type', [],                       of_type('ARRAY')],
    ['an object by class',  bless({}, 'My::A'),       of_type('My::A')],
    ['numbers',             '1.5e3',                  number()],
    ['integers',            -42,                      integer()],
    ['UUIDs',               $Event_id,                uuid()],
    ['UUIDs with dashes',  '0b9f0e2a-1c3d-4e5f-8a6b-7c8d9e0f1a2b', uuid()],
    ['hex ids',            'ab12cd34ef56ab78',                     hex_id(16)],
    ['timestamps',         1_733_400_000.123,                      timestamp()],
    ['ISO timestamps',     '2026-12-05T10:32:54.185Z', iso_timestamp()],
    ['strings by pattern', 'Sentry::Client', string_matching(qr/\ASentry::/)],
    ['bags in any order',  [3, 1, 2],        bag(1, 2, 3)],
    ['bags of matchers',   ['x', 1],         bag(number(), 'x')],
    ['bags, trying each way',    [1, 'x'],        bag(anything(), 'x')],
    ['JSON true as perl true',   JSON::PP::true,  !!1],
    ['JSON false as perl false', JSON::PP::false, !!0],
    ['JSON false as 0',          { ok => JSON::PP::false }, { ok => 0 }],
    [
      'matchers within',
      { event_id => $Event_id, spans => [{ start => 1.5 }] },
      { event_id => uuid(),    spans => [{ start => timestamp() }] }
    ],
  ] => sub ($case, $got, $expected) {
    is_deeply outcome($got, $expected), [!!1];
  };

  it_each 'reports %s' => [
    [
      'the path of a different value',
      { a => [{ b => 'x' }] },
      { a => [{ b => 'y' }] },
      differing('->{a}[0]{b}', q{"x"}, q{"y"})
    ],
    [
      'keys it did not expect, as whole objects differ',
      { a => 1, b => 2 },
      { a => 1 },
      differing('->{b}', '2', 'Does not exist')
    ],
    [
      'missing keys', {},
      { 'a b' => 1 },
      differing(q{->{"a b"}}, 'Does not exist', '1')
    ],
    [
      'elements it did not expect',
      [1, 2], [1], differing('->[1]', '2', 'Does not exist')
    ],
    [
      'undef where a value was expected',
      [undef],
      [''],
      differing('->[0]', 'undef', q{""})
    ],
    [
      'the matcher that failed',
      { id => 'abc' },
      { id => uuid() },
      differing('->{id}', q{"abc"}, 'uuid()')
    ],
    [
      'a reference instead of a value',
      { a => [] },
      { a => 'x' },
      differing('->{a}', '[]', q{"x"})
    ],
    [
      'strings numbers do not match',
      ['nan'], [number()], differing('->[0]', q{"nan"}, 'number()')
    ],
    [
      'bags with an element too many',
      [1, 2, 2],
      bag(1, 2),
      differing('', '[1,2,2]', q{bag(1, 2)})
    ],
    [
      'bags whose elements do not match',
      [1, 3],
      bag(1, 2),
      differing('', '[1,3]', q{bag(1, 2)})
    ],
    [
      'objects of another class',
      bless({}, 'My::A'),
      bless({}, 'My::B'),
      differing('', 'an object of My::A', 'an object of My::B')
    ],
    [
      'line breaks escaped', ["a\nb"],
      ['a'],                 differing('->[0]', q{"a\\nb"}, q{"a"})
    ],
    [
      'integers with leading zeros',
      ['007'], [integer()], differing('->[0]', q{"007"}, 'integer()')
    ],
    [
      'JSON booleans that differ', [JSON::PP::true],
      [!!0],                       differing('->[0]', 'true', q{""})
    ],
  ] => sub ($case, $got, $expected, $outcome) {
    is_deeply outcome($got, $expected), $outcome;
  };
};

runtests;
