# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use HTTP::Status ':constants';
use Mojo::Util qw(dumper);
use Scalar::Util 'looks_like_number';
use Mock::LWP::UserAgent;
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::LwpUserAgent;
use Sentry::Tracing::Span;

describe 'Sentry::Integration::LwpUserAgent' => sub {
  my $http;
  my $integration;

  before each => sub {
    Sentry::Scope->_reset;
    $integration = Sentry::Integration::LwpUserAgent->new;
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => { integrations => [$integration] }));

    $integration->setup_once(sub { });

    $http = Mock::LWP::UserAgent->new(next_status_code => HTTP_CREATED);
  };

  it 'adds a single breadcrumb' => sub {
    $http->get('http://example.com/');

    my @breadcrumbs = Sentry::Scope->get_isolation_scope->breadcrumbs->@*;
    is scalar @breadcrumbs, 1;
  };

  it 'sets request information as breadcrumb item' => sub {
    $http->get('http://example.com/');

    my %crumb = Sentry::Scope->get_isolation_scope->breadcrumbs->[0]->%*;
    ok looks_like_number delete $crumb{timestamp};
    is_deeply \%crumb,
      {
        type     => 'http',
        category => 'http',
        data     => {
          url                         => 'http://example.com/',
          'http.request.method'       => 'GET',
          'http.response.status_code' => HTTP_CREATED,
        },
      };
  };

  it 'sets the Sentry-Trace request header' => sub {
    my $scope = Sentry::Scope->get_current_scope;
    my $span  = Sentry::Tracing::Span->new(tags => { foo => 'bar' });
    $scope->set_span($span);

    $http->get('http://example.com/');

    like $http->requests->[0]->header('Sentry-Trace'),
      qr{\A [a-z0-9]{32} - [a-z0-9]{16} \z}xms;
  };

  describe 'trace_propagation_targets' => sub {
    my $sentry_trace_header_for = sub ($url) {
      Sentry::Scope->get_current_scope->set_span(Sentry::Tracing::Span->new);
      $http->get($url);
      return defined $http->requests->[-1]->header('Sentry-Trace') ? 1 : 0;
    };

    it 'adds the header only for matching URLs' => sub {
      Sentry::Scope->get_client->_options->{trace_propagation_targets} = [
        'api.example.com',     'https://example.com/api',
        'https://example.org', qr{^https://internal\.}
      ];

      is_deeply [
        map { $sentry_trace_header_for->($_) } 'http://api.example.com/x',
        'https://API.Example.com:8443/',
        'https://example.com/api',
        'https://example.com/api/v1',
        'https://EXAMPLE.org:443/any?query',
        'https://internal.example.org/',
        'http://third-party.example.net/?api.example.com',
        'http://api.example.com.example.net/',
        'https://example.com/apis',
        'http://example.com/api/',
        'https://example.com:8443/api/',
        'https://example.org.example.net/',
        'https://example.org@example.net/',
        'https://user@example.org.example.net/'
        ],
        [1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0];
    };

    it 'adds no header without a client' => sub {
      Sentry::Scope->get_global_scope->set_client(undef);

      is $sentry_trace_header_for->('http://api.example.com/x'), 0;
    };
  };

  it 'filters credentials in recorded URLs' => sub {
    $http->get('https://user:pass@example.com/?token=abc&page=2');

    is(Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{data}{url},
      'https://example.com/?token=%5BFiltered%5D&page=2');
  };

  it 'records serializable span data' => sub {
    my $span = Sentry::Tracing::Span->new();
    Sentry::Scope->get_current_scope->set_span($span);

    $http->get('http://example.com/');

    is_deeply [map { $_->op, $_->data, $_->status } $span->spans->[0]],
      [
        'http.client',
        {
          url                         => 'http://example.com/',
          'http.request.method'       => 'GET',
          'http.response.status_code' => HTTP_CREATED,
        },
        'ok'
      ];
  };

  it 'records each request of a redirect chain' => sub {
    my $span = Sentry::Tracing::Span->new();
    Sentry::Scope->get_current_scope->set_span($span);
    $http->responses([
      HTTP::Response->new(302, 'Found', [Location => 'http://example.com/b']),
      HTTP::Response->new(HTTP_OK),
    ]);

    $http->get('http://example.com/a');

    is_deeply [map { $_->description } $span->spans->@*],
      ['GET http://example.com/a', 'GET http://example.com/b'];
  };

  it 'finishes the span and rethrows when the request dies' => sub {
    my $span = Sentry::Tracing::Span->new();
    Sentry::Scope->get_current_scope->set_span($span);
    $http->die_with("connection exploded\n");

    my $error = do {
      local $@;
      eval { $http->get('http://example.com/') };
      $@;
    };

    my ($child) = $span->spans->@*;
    is_deeply [$error, $child->status, defined $child->timestamp],
      ["connection exploded\n", 'internal_error', 1];
  };

  it 'is inactive when the client does not use it' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => { default_integrations => 0 }));

    $http->get('http://example.com/');

    is_deeply(Sentry::Scope->get_isolation_scope->breadcrumbs, []);
  };
};

runtests;
