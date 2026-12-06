use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use HTTP::Tiny;
use Local::HttpServer;
use Local::Recipe qw(recipe);
use Sentry::SDK;
use Sentry::Test;

# The proxy of the developer's machine must not get in the way
delete @ENV{
  qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY),
  qw(no_proxy NO_PROXY)
};

sub answer ($status) {
  return "HTTP/1.1 $status\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
}

# The response context of an answer
sub response ($status) {
  return {
    type        => 'response',
    status_code => $status,
    body_size   => 0,
    headers     => { 'content-length' => '0', connection => 'close' },
  };
}

describe 'Recipe: report failed calls to the APIs you depend on' => sub {
  it 'captures their server errors and rate limits, nothing else' => sub {
    my $sentry = Sentry::Test->start;
    eval recipe('failed-requests') . "\n;1" or die $@;

    # The server stands in for both APIs, as their proxy
    my $server = Local::HttpServer->start(
      map { answer($_) } '503 Service Unavailable',
      '429 Too Many Requests',
      '404 Not Found',
      '500 Internal Server Error'
    );
    my $http = HTTP::Tiny->new(proxy => $server->url);
    $http->post('http://api.payments.example/charges?token=abc');
    $http->get('http://api.payments.example/charges/42');
    $http->get('http://api.payments.example/customers/7');
    $http->get('http://cdn.example/logo.png');
    $server->requests;

    is_deeply [map { [$_->{request}, $_->{contexts}{response}] }
        $sentry->events->@*],
      [
        [
          {
            method       => 'POST',
            url          => 'http://api.payments.example/charges',
            query_string => 'token=[Filtered]',
          },
          response(503),
        ],
        [
          { method => 'GET', url => 'http://api.payments.example/charges/42', },
          response(429),
        ],
      ];
  };
};

runtests;
