use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Base;

use Local::HttpServer;
use Sentry::Transport::Request;
use Sentry::Transport::Response;
use Sentry::Transport::Sender::HttpTiny;
use Test::More;
use Time::HiRes;

sub post ($url, $body = 'envelope') {
  my @responses;
  my $request = Sentry::Transport::Request->new(
    url         => $url,
    headers     => { 'X-Sentry-Auth' => 'Sentry sentry_key=key' },
    body        => $body,
    envelope    => 'not used',
    on_response => sub ($response) { push @responses, $response },
  );
  Sentry::Transport::Sender::HttpTiny->new->send($request);
  return @responses;
}

subtest 'posts the request' => sub {
  my $server = Local::HttpServer->start(
    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}");

  my @responses = post($server->url('/api/1/envelope/'), 'data');
  my ($request) = $server->requests->@*;

  is_deeply \@responses,
    [
      Sentry::Transport::Response->new(
        status      => 200,
        rate_limits => undef,
        retry_after => undef
      )
    ];
  like $request, qr{\APOST /api/1/envelope/ HTTP/1.1\r\n};
  like $request, qr{^X-Sentry-Auth: Sentry sentry_key=key\r$}m;
  like $request, qr{\r\n\r\ndata\z};
};

subtest 'reads rate limits' => sub {
  my $server = Local::HttpServer->start(
    join "\r\n",
    'HTTP/1.1 429 Too Many Requests',
    'X-Sentry-Rate-Limits: 60:error:key',
    'X-Sentry-Rate-Limits: 3600:transaction:org',
    'Retry-After: 60',
    'Content-Length: 0',
    '',
    ''
  );

  my @responses = post($server->url);
  $server->requests;

  is_deeply \@responses,
    [
      Sentry::Transport::Response->new(
        status      => 429,
        rate_limits => '60:error:key,3600:transaction:org',
        retry_after => 60,
      )
    ];
};

subtest 'reports failures without response' => sub {
  my $server = Local::HttpServer->start;
  $server->requests;

  my ($response) = post($server->url);

  is_deeply [$response->is_network_error, $response->error =~ /connect/i],
    [1, 1];
};

subtest 'gives up on a server that never answers' => sub {
  my $server = Local::HttpServer->start(undef);

  my $started    = Time::HiRes::time;
  my ($response) = post($server->url);
  my $waited     = Time::HiRes::time - $started;
  $server->stop;

  is_deeply [$response->is_network_error, $waited < 4], [1, 1];
};

subtest 'ignores a proxy environment it cannot use' => sub {
  my $server
    = Local::HttpServer->start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  local $ENV{http_proxy} = 'proxy.example.com:3128';

  my ($response, $warning);
  {
    local *STDERR;
    open STDERR, '>', \$warning or die $!;
    ($response) = post($server->url);
  }
  $server->requests;

  is_deeply [$response->status, $warning =~ /Ignoring the proxy environment/],
    [200, 1];
};

subtest 'verifies certificates' => sub {
  is(Sentry::Transport::Sender::HttpTiny->new->_http->verify_SSL, 1);
};

done_testing;
