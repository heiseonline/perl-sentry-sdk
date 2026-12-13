use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON qw(json_true);
use Sentry::Internal::Tracing::IgnoreSpans ();

# Spec: telemetry/spans/#filtering
describe 'Sentry::Internal::Tracing::IgnoreSpans' => sub {
  my sub ignored($pattern, $name, %attributes) {
    return Sentry::Internal::Tracing::IgnoreSpans->parse([$pattern])->matches(
      $name,
      \%attributes,
    );
  }

  it 'takes a single pattern or a list, filters with all their parts' => sub {
    is_deeply
      [
        Sentry::Internal::Tracing::IgnoreSpans->parse('health')->patterns,
        Sentry::Internal::Tracing::IgnoreSpans->parse([
          qr/\AGET/,
          { name => 'db' },
        ])->patterns,
      ],
      [['health'], [qr/\AGET/, { name => 'db', attributes => {} }]];
  };

  it 'refuses what it could not match, or would match always' => sub {
    my sub error_of($value) {
      eval {
        Sentry::Internal::Tracing::IgnoreSpans->parse($value);
        1;
      } and return undef;
      return $@;
    }
    my $attribute = 'the attribute x of a filter of ignore_spans';
    is_deeply
      [
        map { error_of($_) }
          undef,
          [[]],
          { nmae => 'typo' },
          {},
          { attributes => [] },
          { attributes => { x => [qr/a/] } },
          { name => ['a', 'b'] },
          '',
          { attributes => { x => undef } },
          { attributes => { x => { a => 1 } } },
          { attributes => { x => '' } },
          { attributes => { x => ['a', undef] } },
          [
            'ok',
            { attributes => { x => json_true, y => [1, json_true], z => \1 } },
          ],
      ],
      [
        "not a string or regex\n",
        "not a string or regex\n",
        "unknown keys nmae in a filter of ignore_spans\n",
        "a filter of ignore_spans needs a name or attributes\n",
        "the attributes of a filter of ignore_spans are no hash\n",
        "lists in a filter of ignore_spans match equal lists, without regexes\n",
        "not a string or regex\n",
        "an empty string would ignore every span\n",
        "$attribute is no value, regex or list of values\n",
        "$attribute is no value, regex or list of values\n",
        "$attribute would match every string\n",
        "$attribute is a list of other than values\n",
        undef,
      ];
  };

  it 'is the same for the same list of the options' => sub {
    my $patterns = ['health'];
    my $of = Sentry::Internal::Tracing::IgnoreSpans->of($patterns);
    is_deeply
      [
        $of == Sentry::Internal::Tracing::IgnoreSpans->of($patterns),
        $of == Sentry::Internal::Tracing::IgnoreSpans->of(['health']),
        $of->patterns,
      ],
      [!!1, !!0, ['health']];
  };

  it 'matches names containing a string, or by regex' => sub {
    is_deeply
      [
        ignored('health', 'GET /healthz'),
        ignored(qr/\AGET/, 'GET /healthz'),
        ignored('health', 'GET /'),
      ],
      [!!1, !!1, !!0];
  };

  it 'matches filters by name and all their attributes' => sub {
    my $filter = {
      name => 'GET',
      attributes => { 'sentry.op' => 'http.client' },
    };
    is_deeply
      [
        ignored($filter, 'GET /', 'sentry.op' => 'http.client'),
        ignored($filter, 'POST /', 'sentry.op' => 'http.client'),
        ignored($filter, 'GET /', 'sentry.op' => 'db'),
        ignored($filter, 'GET /'),
      ],
      [!!1, !!0, !!0, !!0];
  };

  it 'matches string values by their pattern, others by type and value' => sub {
    my sub attribute($expected, $value) {
      return ignored({ attributes => { x => $expected } }, 'span', x => $value);
    }
    is_deeply
      [
        attribute('42', 'x42y'),
        attribute(qr/\d/, 'x42y'),
        attribute(42, 42),
        attribute(42, '42'),
        attribute(42, '1420'),
        attribute('42', 42),
        attribute(json_true, json_true),
      ],
      [!!1, !!1, !!1, !!0, !!0, !!0, !!1];
  };

  it 'matches lists only if equal, element by element' => sub {
    my sub attribute($expected, $value) {
      return ignored({ attributes => { x => $expected } }, 'span', x => $value);
    }
    is_deeply
      [
        attribute(['a', 1], ['a', 1]),
        attribute(['a', 1], ['a', '1']),
        attribute(['a'], ['abc']),
        attribute(['a', 'b'], ['a']),
        attribute(['a'], 'a'),
      ],
      [!!1, !!0, !!0, !!0, !!0];
  };
};

runtests;
