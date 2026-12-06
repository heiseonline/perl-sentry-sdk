use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON                 qw(true);
use Sentry::Internal::Tracing::IgnoreSpans qw(is_ignored_span);

# https://develop.sentry.dev/sdk/telemetry/spans/#ignorespans
describe 'is_ignored_span' => sub {
  my sub ignored ($pattern, $name, %attributes) {
    return is_ignored_span([$pattern], $name, \%attributes);
  }

  it 'matches names containing a string, or by regex' => sub {
    is_deeply [
      ignored('health',  'GET /healthz'),
      ignored(qr/\AGET/, 'GET /healthz'),
      ignored('health',  'GET /'),
      ],
      [!!1, !!1, !!0];
  };

  it 'matches filters by name and all their attributes' => sub {
    my $filter
      = { name => 'GET', attributes => { 'sentry.op' => 'http.client' } };
    is_deeply [
      ignored($filter, 'GET /',  'sentry.op' => 'http.client'),
      ignored($filter, 'POST /', 'sentry.op' => 'http.client'),
      ignored($filter, 'GET /',  'sentry.op' => 'db'),
      ignored($filter, 'GET /'),
      ],
      [!!1, !!0, !!0, !!0];
  };

  it 'matches string values by their pattern, others by type and value' =>
    sub {
      my sub attribute ($expected, $value) {
        return ignored({ attributes => { x => $expected } }, 'span',
          x => $value);
      }
      is_deeply [
        attribute('42',   'x42y'),
        attribute(qr/\d/, 'x42y'),
        attribute(42,     42),
        attribute(42,     '42'),
        attribute(42,     '1420'),
        attribute('42',   42),
        attribute(true,   true),
      ],
      [!!1, !!1, !!1, !!0, !!0, !!0, !!1];
    };

  it 'matches lists only if equal, element by element' => sub {
    my sub attribute ($expected, $value) {
      return ignored({ attributes => { x => $expected } }, 'span',
        x => $value);
    }
    is_deeply [
      attribute(['a', 1],   ['a', 1]),
      attribute(['a', 1],   ['a', '1']),
      attribute(['a'],      ['abc']),
      attribute([qr/a/],    ['a']),
      attribute(['a', 'b'], ['a']),
      attribute(['a'],      'a'),
      ],
      [!!1, !!0, !!0, !!0, !!0, !!0];
  };
};

runtests;
