use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Hash::Util ();
use Sentry::Internal::JSON qw(encode_json json_true);
use Sentry::Internal::Normalizer;
use Sentry::Options ();
use Tie::Array ();
use Tie::Hash ();

{
  package My::Plain;
  use Sentry::Internal::Base -base;

  package My::Serializable;
  use Sentry::Internal::Base -base;
  has 'nested';
  sub TO_JSON {
    { id => 7, nested => $_[0]{nested} };
  }

  package My::Broken;
  use Sentry::Internal::Base -base;
  sub TO_JSON {
    die 'broken';
  }
}

describe 'Sentry::Internal::Normalizer' => sub {
  my $normalizer;

  before each => sub { $normalizer = Sentry::Internal::Normalizer->new };

  it 'keeps plain data and booleans' => sub {
    is_deeply
      $normalizer->normalize({
        a => [1, 'two', undef, \1, json_true],
        b => { c => 'd' },
      }),
      { a => [1, 'two', undef, \1, json_true], b => { c => 'd' } };
  };

  it 'breaks cycles' => sub {
    my $data = { name => 'root', list => [] };
    $data->{self} = $data;
    push $data->{list}->@*, $data->{list};

    is_deeply $normalizer->normalize($data), {
      name => 'root',
      self => '[Circular ~]',
      list => ['[Circular ~]'],
    };
  };

  it 'keeps repeated references that are no cycle' => sub {
    my $shared = { a => 1 };

    is_deeply $normalizer->normalize([$shared, $shared]), [
      { a => 1 },
      { a => 1 },
    ];
  };

  it 'limits the depth' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(depth => 2);

    is_deeply
      $normalizer->normalize({
        a => { b => { c => 1 }, l => [[1]] },
      }),
      { a => { b => '[Object]', l => '[Array]' } };
  };

  it 'limits the breadth' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(max_breadth => 2);

    is_deeply $normalizer->normalize({ list => [1, 2, 3], c => 3, a => 1 }), {
      a => 1,
      c => 3,
      '...' => '[MaxProperties ~]',
    };
    is_deeply $normalizer->normalize([1, 2, 3]), [1, 2, '[MaxProperties ~]'];
  };

  # Span attributes are normalized when set and again when sent
  it 'keeps what it cut as it is when normalizing it again' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(max_breadth => 2);
    my $cut = $normalizer->normalize({ b => 2, a => 1, c => 3 });

    is_deeply [$cut, $normalizer->normalize($cut)],
      [map { { a => 1, b => 2, '...' => '[MaxProperties ~]' } } 1 .. 2];
  };

  it 'limits the length of strings, keeping numbers' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(max_value_length => 5);
    my $number = 1234567;

    is
      encode_json(
        $normalizer->normalize({
          text => 'abcdefgh',
          short => 'abcde',
          number => $number,
        }),
      ),
      encode_json({ number => 1234567, short => 'abcde', text => 'ab...' });
  };

  # Most attributes are short plain values: the same result without
  # walking them, and the caller's numbers stay numbers
  it 'normalizes each attribute like normalize' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(max_value_length => 5);
    my %attributes = (
      text => 'abcdefgh',
      short => 'abcde',
      number => 1234567,
      double => 1.5,
      flag => json_true,
      none => undef,
      glob => *STDERR,
      list => ['abcdefgh', 12],
    );

    my $normalized = $normalizer->normalize_attributes(\%attributes);

    is_deeply
      [encode_json($normalized), encode_json({ %attributes, glob => undef })],
      [
        encode_json({
          text => 'ab...',
          short => 'abcde',
          number => 1234567,
          double => 1.5,
          flag => json_true,
          none => undef,
          glob => '*main::STDERR',
          list => ['ab...', 12],
        }),
        encode_json({
          text => 'abcdefgh',
          short => 'abcde',
          number => 1234567,
          double => 1.5,
          flag => json_true,
          none => undef,
          glob => undef,
          list => ['abcdefgh', 12],
        }),
      ];
  };

  # One normalizer serves all spans and logs of a client
  it 'gives each call a node budget of its own' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(node_budget => 3);

    is_deeply [map { $normalizer->normalize([1, 2]) } 1 .. 2],
      [map { [1, 2] } 1 .. 2];
  };

  # The parts of one event
  it 'shares the node budget among calls if asked to' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(
      node_budget => 3,
      shares_node_budget => !!1,
    );

    is_deeply [map { $normalizer->normalize([1, 2]) } 1 .. 2],
      [[1, 2], '[Array]'];
  };

  it 'gives each set of attributes a node budget of its own' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(node_budget => 3);

    is_deeply
      [map { $normalizer->normalize_attributes({ list => [1, 2] }) } 1 .. 2],
      [map { { list => [1, 2] } } 1 .. 2];
  };

  it 'serializes objects with TO_JSON, stringifies others' => sub {
    my $plain = My::Plain->new;
    my $broken = My::Broken->new;
    my $code = sub {};
    my $data = {
      plain => $plain,
      broken => $broken,
      code => $code,
      regex => qr/x/,
      serializable => My::Serializable->new(nested => My::Plain->new),
    };

    my $normalized = $normalizer->normalize($data);

    is_deeply $normalized, {
      plain => "$plain",
      broken => "$broken",
      code => "$code",
      regex => "${\ qr/x/}",
      serializable => { id => 7, nested => "$data->{serializable}{nested}" },
    };
    ok encode_json($normalized);
  };

  # Reading a key they lack dies (Hash::Util, fields)
  it 'normalizes restricted hashes' => sub {
    my $restricted = Hash::Util::lock_hashref({ a => 1 });

    is_deeply $normalizer->normalize({ restricted => $restricted }), {
      restricted => { a => 1 },
    };
  };

  it 'cuts the string of an object whose TO_JSON dies' => sub {
    $normalizer = Sentry::Internal::Normalizer->new(max_value_length => 10);

    is $normalizer->normalize(My::Broken->new), 'My::Bro...';
  };

  it 'stringifies globs' => sub {
    is encode_json($normalizer->normalize({ errors => *STDERR })),
      '{"errors":"*main::STDERR"}';
  };

  it 'leaves a hash alone that a loop iterates over' => sub {
    my %iterated = map { ($_ => 1) } 1 .. 3;
    my ($iterations, $normalized) = (0);
    while (my ($key) = each %iterated) {
      $normalized = $normalizer->normalize({ iterated => \%iterated });
      last if ++$iterations > 3;
    }

    is_deeply [$iterations, $normalized], [3, { iterated => '[Object]' }];
  };

  describe 'with max_nodes' => sub {
    before each => sub {
      $normalizer = Sentry::Internal::Normalizer->new(
        max_breadth => 3,
        max_nodes => 6,
      );
    };

    it 'enters no container beyond that many values' => sub {
      is_deeply
        $normalizer->normalize({
          a => [1, 2],
          b => { c => 1 },
          c => [3],
        }),
        { a => [1, 2], b => { c => 1 }, c => '[Array]' },
        'hash';
      is_deeply $normalizer->normalize([[1, 2, 3], [4], [5]]),
        [[1, 2, 3], [4], '[Array]'],
        'array';
    };

    it 'stringifies objects without calling TO_JSON' => sub {
      my $object = My::Serializable->new;
      is_deeply $normalizer->normalize([$object]), ["$object"];
    };

    # Through fallback, "$object" would count a DBIx::Class result set
    it 'calls no overloads but the stringification of objects' => sub {
      package My::Counted {
        our $converted = 0;
        use overload '0+' => sub {
          $converted++;
          42;
        },
          bool => sub {
            $converted++;
            1;
          },
          fallback => 1;
      }

      package My::Named {
        use overload '""' => sub { 'a name' };
      }
      my $counted = bless {}, 'My::Counted';

      is_deeply
        [
          $normalizer->normalize([$counted, bless {}, 'My::Named']),
          $My::Counted::converted,
        ],
        [[overload::StrVal($counted), 'a name'], 0];
    };

    it 'leaves tied containers alone' => sub {
      tie my %hash, 'Tie::StdHash';
      tie my @array, 'Tie::StdArray';
      %hash = (a => 1);
      @array = (1);

      is_deeply $normalizer->normalize([\%hash, \@array]), [
        '[Object]',
        '[Array]',
      ];
    };

    it 'copies booleans and stringifies other references to scalars' => sub {
      my $text = 'text';
      my $normalized = $normalizer->normalize([\1, \0, \$text]);

      is_deeply [$normalized, $normalized->[0] == \1],
        [[\1, \0, "${\ \$text}"], ''];
    };

    it 'takes the first keys of a hash' => sub {
      my %big = map { ($_ => 1) } 'a' .. 'z';

      is_deeply $normalizer->normalize(\%big), {
        a => 1,
        b => 1,
        c => 1,
        '...' => '[MaxProperties ~]',
      };
    };

    it 'takes any keys of a huge hash' => sub {
      my %huge = map { ($_ => 1) } 'aaa' .. 'azz';
      my $normalized = $normalizer->normalize(\%huge);
      my @keys = grep { $_ ne '...' } keys %$normalized;

      is_deeply [scalar @keys, $normalized->{'...'}, scalar keys %huge],
        [3, '[MaxProperties ~]', 676];
    };
  };
};

describe 'Sentry::Internal::Normalizer->for_attributes' => sub {
  # A span or log would make one otherwise
  it 'makes one normalizer per options' => sub {
    my ($options, $other) = map { Sentry::Options->new({}) } 1 .. 2;
    my ($first, $again, $of_other) = map {
      Sentry::Internal::Normalizer->for_attributes($_)
    } $options, $options, $other;

    is_deeply [$again == $first, $of_other == $first], [!!1, !!0];
  };
};

runtests;
