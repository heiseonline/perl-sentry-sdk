use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::JSON qw(encode_json true);
use Sentry::Normalizer;

{

  package My::Plain;
  use Sentry::Base -base;

  package My::Serializable;
  use Sentry::Base -base;
  sub TO_JSON { { id => 7, nested => $_[0]{nested} } }

  package My::Broken;
  use Sentry::Base -base;
  sub TO_JSON { die 'broken' }
}

describe 'Sentry::Normalizer' => sub {
  my $normalizer;

  before each => sub {
    $normalizer = Sentry::Normalizer->new;
  };

  it 'keeps plain data and booleans' => sub {
    is_deeply $normalizer->normalize(
      { a => [1, 'two', undef, \1, true], b => { c => 'd' } }),
      { a => [1, 'two', undef, \1, true], b => { c => 'd' } };
  };

  it 'breaks cycles' => sub {
    my $data = { name => 'root', list => [] };
    $data->{self} = $data;
    push $data->{list}->@*, $data->{list};

    is_deeply $normalizer->normalize($data),
      { name => 'root', self => '[Circular ~]', list => ['[Circular ~]'] };
  };

  it 'keeps repeated references that are no cycle' => sub {
    my $shared = { a => 1 };

    is_deeply $normalizer->normalize([$shared, $shared]),
      [{ a => 1 }, { a => 1 }];
  };

  it 'limits the depth' => sub {
    $normalizer->depth(2);

    is_deeply $normalizer->normalize({
      a => { b => { c => 1 }, l => [[1]] } }),
      { a => { b => '[Object]', l => '[Array]' } };
  };

  it 'limits the breadth' => sub {
    $normalizer->max_breadth(2);

    is_deeply $normalizer->normalize({ list => [1, 2, 3], c => 3, a => 1 }),
      { a => 1, c => 3, '...' => '[MaxProperties ~]' };
    is_deeply $normalizer->normalize([1, 2, 3]), [1, 2, '[MaxProperties ~]'];
  };

  it 'limits the length of strings, keeping numbers' => sub {
    $normalizer->max_value_length(5);
    my $number = 1234567;

    is encode_json($normalizer->normalize(
      { text => 'abcdefgh', short => 'abcde', number => $number }
      )),
      encode_json({ number => 1234567, short => 'abcde', text => 'ab...' });
  };

  it 'serializes objects with TO_JSON, stringifies others' => sub {
    my $plain  = My::Plain->new;
    my $broken = My::Broken->new;
    my $code   = sub { };
    my $data   = {
      plain        => $plain,
      broken       => $broken,
      code         => $code,
      regex        => qr/x/,
      serializable => My::Serializable->new(nested => My::Plain->new),
    };

    my $normalized = $normalizer->normalize($data);

    is_deeply $normalized,
      {
        plain        => "$plain",
        broken       => "$broken",
        code         => "$code",
        regex        => "${\ qr/x/}",
        serializable => { id => 7, nested => "$data->{serializable}{nested}" },
      };
    ok encode_json($normalized);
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
};

runtests;
