use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Local::HttpServer;
use Local::Fork qw(in_child);
use Sentry::Test::Clock;
use Sentry::Transport::Connection;
use Sentry::Transport::Request;
use Sentry::Transport::Response;
use Sentry::Transport::Sender::HttpTiny;
use Test::More;
use Time::HiRes;

# For the real waits: far shorter than the default
use constant TIMEOUT => 0.2;

# The proxy of the developer's machine must not get in the way
delete @ENV{
  qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY),
  qw(no_proxy NO_PROXY)
};

sub sender ($url, %connection) {
  my $timeout = delete $connection{timeout};
  return Sentry::Transport::Sender::HttpTiny->new(
    connection =>
      Sentry::Transport::Connection->new(url => $url, %connection),
    defined $timeout ? (timeout => $timeout) : (),
  );
}

sub post ($url, %connection) {
  return post_with(sender($url, %connection), $url);
}

sub post_with ($sender, $url, $body = 'envelope') {
  my @responses;
  my $request = Sentry::Transport::Request->new(
    url         => $url,
    headers     => { 'X-Sentry-Auth' => 'Sentry sentry_key=key' },
    body        => $body,
    envelope    => 'not used',
    on_response => sub ($response, $) { push @responses, $response },
  );
  $sender->send($request);
  return @responses;
}

subtest 'posts the request' => sub {
  my $server = Local::HttpServer->start(
    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}");

  my $url       = $server->url('/api/1/envelope/');
  my @responses = post_with(sender($url), $url, 'data');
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

# [response, size of the body kept] of an answer with a big body
sub kept_body ($status_line) {
  my $server = Local::HttpServer->start(
    "$status_line\r\nContent-Length: 1000000\r\n\r\n" . 'x' x 1_000_000);
  my $url = $server->url('/api/1/envelope/');

  my @kept;
  my $post = \&HTTP::Tiny::post;
  no warnings 'redefine';
  local *HTTP::Tiny::post = sub (@arguments) {
    my $response = $post->(@arguments);
    push @kept, length($response->{content} // '');
    return $response;
  };
  my ($response) = post_with(sender($url), $url);
  return [$response, @kept];
}

subtest 'never keeps the response body' => sub {
  is_deeply kept_body('HTTP/1.1 200 OK'),
    [
      Sentry::Transport::Response->new(
        status      => 200,
        rate_limits => undef,
        retry_after => undef
      ),
      0
    ];
};

# HTTP::Tiny ignores the data callback for them
subtest 'gives up on big bodies of other responses' => sub {
  my ($response, $kept) = kept_body('HTTP/1.1 429 Too Many Requests')->@*;

  is_deeply [$response->is_network_error, $kept < 100_000], [1, 1];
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

subtest 'gives up on a server that never answers within the timeout' => sub {
  my $server = Local::HttpServer->start(undef);

  my $started    = Time::HiRes::time;
  my ($response) = post($server->url, timeout => TIMEOUT);
  my $waited     = Time::HiRes::time - $started;
  $server->stop;

  # The server hangs up after 5 seconds
  is_deeply [$response->is_network_error, $waited >= TIMEOUT && $waited < 3],
    [1, 1];
};

subtest 'waits 2 seconds by default' => sub {
  is sender('http://127.0.0.1/')->timeout, 2;
};

subtest 'limits the request as a whole, not each read' => sub {

  # Each header within a quarter of the timeout, all of them in 2 seconds
  my $server = Local::HttpServer->start(Local::HttpServer->trickled(
    TIMEOUT / 4,
    "HTTP/1.1 200 OK\r\n",
    map {"X-Slow: $_\r\n"} 1 .. 40
  ));

  my $started    = Time::HiRes::time;
  my ($response) = post($server->url, timeout => TIMEOUT);
  my $waited     = Time::HiRes::time - $started;
  $server->stop;

  is_deeply [$response->is_network_error,
    $waited >= TIMEOUT && $waited < 1.5], [1, 1];
};

subtest 'limits the TLS handshake' => sub {
  my $server = Local::HttpServer->start(undef);

  my $started = Time::HiRes::time;
  my ($response)
    = post('https://127.0.0.1:' . $server->port . '/', timeout => TIMEOUT);
  my $waited = Time::HiRes::time - $started;
  $server->stop;

  # The server hangs up after 5 seconds
  is_deeply [$response->is_network_error, $waited >= TIMEOUT && $waited < 3],
    [1, 1];
};

subtest 'does not follow redirects' => sub {
  my $elsewhere = Local::HttpServer->start(Local::HttpServer->ok);
  my $server
    = Local::HttpServer->start("HTTP/1.1 303 See Other\r\nLocation: "
      . $elsewhere->url('/stolen')
      . "\r\nContent-Length: 0\r\n\r\n");

  my ($response) = post($server->url);
  $server->requests;
  $elsewhere->stop;

  is_deeply [$response->status, $elsewhere->requests], [303, []];
};

subtest 'sends through the proxy of the connection' => sub {
  my $proxy = Local::HttpServer->start(Local::HttpServer->ok);
  local $ENV{http_proxy} = 'http://127.0.0.1:1';

  my ($response)
    = post('http://sentry.example.com/api/1/envelope/',
      http_proxy => $proxy->url);
  my ($request) = $proxy->requests->@*;

  is $response->status, 200;
  like $request, qr{\APOST http://sentry\.example\.com/api/1/envelope/ };
};

subtest 'reads no proxy of the environment the connection ignores' => sub {
  my $server = Local::HttpServer->start(Local::HttpServer->ok);
  local $ENV{all_proxy} = 'http://127.0.0.1:1';

  my ($response) = post($server->url, http_proxy => '');
  $server->requests;

  is $response->status, 200;
};

subtest 'verifies certificates' => sub {

  # HTTP::Tiny would not verify by default with this
  local $ENV{PERL_HTTP_TINY_SSL_INSECURE_BY_DEFAULT} = 1;
  my $server = Local::HttpServer->start_tls(Local::HttpServer->ok);

  my ($response) = post($server->url);
  $server->stop;

  is_deeply [$response->is_network_error, $response->error =~ /certificate/],
    [1, 1];
};

subtest 'trusts the certificates of ca_certs' => sub {
  my $server = Local::HttpServer->start_tls(Local::HttpServer->ok);

  my ($response) = post($server->url, ca_certs => Local::HttpServer->ca_file);
  $server->requests;

  is $response->status, 200;
};

subtest 'uses a client of its own in a forked child' => sub {
  my $sender = sender('https://sentry.example.com/');
  my $parent = $sender->_client;
  my $same   = $sender->_client;

  is_deeply [$same == $parent, in_child(sub { $sender->_client == $parent })],
    [!!1, !!0];
};

subtest 'opens a new connection after disconnect' => sub {
  my $sender = sender('https://sentry.example.com/');
  my $before = $sender->_client;
  $sender->disconnect;

  isnt $sender->_client, $before;
};

subtest 'closes a connection unused for idle_timeout seconds' => sub {
  my $server
    = Local::HttpServer->start(Local::HttpServer->ok, Local::HttpServer->ok);
  my $url    = $server->url('/api/1/envelope/');
  my $sender = sender($url);
  is $sender->closes_at, undef, 'none before the first request';

  my $clock = Sentry::Test::Clock->freeze(1_000_000);
  post_with($sender, $url);
  my $client    = $sender->_client;
  my $closes_at = $sender->closes_at;
  $clock->advance(29.9);
  $sender->close_idle;
  my $kept = $sender->_client == $client;
  $clock->advance(0.1);
  $sender->close_idle;

  is_deeply [$closes_at, $kept, $sender->closes_at,
    $sender->_client == $client],
    [30, !!1, undef, !!0];
  $server->stop;
};

# Sentry may close an idle connection while the request goes out on it
subtest 'opens a new connection for a request after idle_timeout' => sub {
  my $server
    = Local::HttpServer->start(Local::HttpServer->ok, Local::HttpServer->ok);
  my $url    = $server->url('/api/1/envelope/');
  my $sender = sender($url);
  $sender->idle_timeout(0);
  post_with($sender, $url);
  my $client = $sender->_client;

  my @responses = post_with($sender, $url);

  is_deeply [$responses[0]->status, $sender->_client == $client], [200, ''];
  $server->stop;
};

done_testing;
