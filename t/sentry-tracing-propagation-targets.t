use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Tracing::PropagationTargets;

# https://develop.sentry.dev/sdk/foundations/trace-propagation/#tracepropagationtargets
describe 'Sentry::Internal::Tracing::PropagationTargets' => sub {
  my sub matches($targets, @urls) {
    my $matcher = Sentry::Internal::Tracing::PropagationTargets->new(
      targets => $targets,
    );
    return [map { $matcher->matches($_) } @urls];
  }

  it 'matches URLs containing a string, or by regex, as in the spec' => sub {
    is_deeply
      matches(
        ['localhost', qr{^/}, qr{myApi.com/v[2-4]}],
        'localhost:8443/api/users',
        'mylocalhost:8080/api/users',
        '/api/envelopes',
        'myApi.com/v2/projects',
        'someHost.com/data',
        'myApi.com/v1/projects',
      ),
      [(!!1) x 4, (!!0) x 2];
  };

  # Strings are no hosts: a strict match takes a regex
  it 'matches a string anywhere in the URL, case-sensitively' => sub {
    is_deeply
      matches(
        ['api.example.com'],
        'https://evil.example/?api.example.com',
        'https://API.example.com/',
      ),
      [!!1, !!0];
  };

  it 'keeps the trace to the hosts of the strict regex the docs give' => sub {
    is_deeply
      matches(
        [qr{\Ahttps://(?:[\w-]+\.)*example\.com(?::\d+)?(?:[/?#]|\z)}],
        'https://example.com/',
        'https://api.example.com:8443/x',
        'https://example.com.elsewhere.example/',
        'https://example.com@elsewhere.example/',
        'https://elsewhere.example/?example.com',
        'https://myexample.com/',
      ),
      [(!!1) x 2, (!!0) x 4];
  };

  it 'matches all URLs without targets, none with an empty list' => sub {
    is_deeply
      [
        matches(undef, 'https://example.com/')->[0],
        matches([], 'https://example.com/')->[0],
      ],
      [!!1, !!0];
  };
};

runtests;
