use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::HttpServer;
use Local::Capture qw(stderr_of);
use Local::Fork    qw(in_child);
use Local::Mock    qw(spy stub wrap);
use Sentry::Test::Clock;
use Sentry::Internal::Transport::Connection;
use Sentry::Internal::Transport::Request;
use Sentry::Internal::Deadline;
use Sentry::Internal::Transport::Response;
use Sentry::Internal::Transport::Retry;
use Sentry::Internal::Transport::Delivery::HttpTiny;
use Time::HiRes;

# For the real waits: far shorter than the default
use constant TIMEOUT => 0.2;

# The proxy of the developer's machine must not get in the way
delete @ENV{
  qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY),
  qw(no_proxy NO_PROXY)
};

sub delivery ($url, %connection) {
  my %options = (
    timeout => 2,
    map { exists $connection{$_} ? ($_ => delete $connection{$_}) : () }
      qw(timeout waited on_pause idle_timeout)
  );
  return Sentry::Internal::Transport::Delivery::HttpTiny->new(
    connection =>
      Sentry::Internal::Transport::Connection->new(url => $url, %connection),
    %options,
  );
}

sub post ($url, %connection) {
  return post_with(delivery($url, %connection), $url);
}

sub post_with ($delivery, $url, $body = 'envelope', %request) {
  my @responses;
  my $request = Sentry::Internal::Transport::Request->new(
    %request,
    url         => $url,
    headers     => { 'X-Sentry-Auth' => 'Sentry sentry_key=key' },
    body        => $body,
    envelope    => 'not used',
    on_response => sub ($response, $) { push @responses, $response },
  );
  $delivery->send($request);
  return @responses;
}

it 'posts the request' => sub {
  my $server = Local::HttpServer->start(
    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}");

  my $url       = $server->url('/api/1/envelope/');
  my @responses = post_with(delivery($url), $url, 'data');
  my ($request) = $server->requests->@*;

  is_deeply \@responses,
    [
      Sentry::Internal::Transport::Response->new(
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
  wrap(
    'HTTP::Tiny',
    'post',
    sub ($post, @arguments) {
      my $response = $post->(@arguments);
      push @kept, length($response->{content} // '');
      return $response;
    }
  );
  my ($response) = post_with(delivery($url), $url);
  return [$response, @kept];
}

it 'never keeps the response body' => sub {
  is_deeply kept_body('HTTP/1.1 200 OK'),
    [
      Sentry::Internal::Transport::Response->new(
        status      => 200,
        rate_limits => undef,
        retry_after => undef
      ),
      0
    ];
};

# HTTP::Tiny ignores the data callback for them
# A failure of its own: the same response would exceed the limit again
it 'gives up on big bodies of other responses' => sub {
  my ($response, $kept) = kept_body('HTTP/1.1 429 Too Many Requests')->@*;

  is_deeply [$response, $kept < 100_000],
    [
      Sentry::Internal::Transport::Response->new(
        error => "Size of response body exceeds the maximum allowed of 65536\n",
        sdk_error => !!1,
      ),
      !!1
    ];
};

describe 'tells failures of the SDK and HTTP::Tiny from network errors' => sub {
  my $failure;
  before each => sub {
    stub('HTTP::Tiny', 'post', sub (@) {$failure});
  };

  # What the delivery makes of HTTP::Tiny's report of $error, without
  # retrying
  my $response_to = sub ($error) {
    $failure
      = { status => 599, reason => 'Internal Exception', content => $error };
    my ($response) = post_with(
      delivery(
        'http://127.0.0.1:9/',
        on_pause => sub ($) { Sentry::Internal::Deadline->after(0) }
      ),
      'http://127.0.0.1:9/'
    );
    return $response;
  };

  # The same for every envelope, until the configuration is fixed
  it 'failures of its configuration' => sub {
    my @errors = (
      "Unsupported URL scheme 'ftp'\n",
      "Cannot parse URL: 'sentry'\n",
      "http_proxy URL must be in format http[s]://[auth@]<host>:<port>/\n",
      "No https_proxy defined",
      "Can't proxy https over https: /api/1/envelope/ via https://proxy/",
      "IO::Socket::SSL 1.42 must be installed for https support\n",
      "Net::SSLeay 1.49 must be installed for https support\n",
      "SSL_ca_file '/ca.pem' not found or not readable\n",
      "Couldn't find a CA bundle with which to verify the SSL certificate.\n",
    );

    is_deeply [map { $response_to->($_) } @errors], [
      map {
        Sentry::Internal::Transport::Response->new(
          error         => $_,
          sdk_error     => !!1,
          misconfigured => !!1
        )
      } @errors
    ];
  };

  it 'failures of its own with single envelopes' => sub {
    my @errors = (
      "Invalid HTTP header field value (X-Sentry-Auth): x\n",
      "Wide character in request message body\n",
      "Size of response body exceeds the maximum allowed of 65536\n",
    );

    is_deeply [map { $response_to->($_) } @errors], [
      map {
        Sentry::Internal::Transport::Response->new(
          error     => $_,
          sdk_error => !!1
        )
      } @errors
    ];
  };

  it 'failed name resolution is final' => sub {
    is_deeply [
      map { $response_to->($_)->transient }
        "Could not connect to 'sentry.invalid:443': nodename nor servname provided, or not known\n",
      "Could not connect to 'sentry.invalid:443': Name or service not known\n",
      ],
      [!!0, !!0];
  };

  it 'failures on the way to Sentry' => sub {
    my %errors = (
      "Could not connect to '127.0.0.1:9': Connection refused\n"      => !!1,
      "Unexpected end of stream while looking for line\n"             => !!1,
      "SSL connection failed for sentry: certificate verify failed\n" => !!0,
      "Malformed Status-Line: junk\n"                                 => !!0,
    );

    is_deeply [map { $response_to->($_) } sort keys %errors], [
      map {
        Sentry::Internal::Transport::Response->new(
          error     => $_,
          transient => $errors{$_}
        )
      } sort keys %errors
    ];
  };
};

it 'reads rate limits' => sub {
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
      Sentry::Internal::Transport::Response->new(
        status      => 429,
        rate_limits => '60:error:key,3600:transaction:org',
        retry_after => 60,
      )
    ];
};

it 'reports failures without response' => sub {
  my $server = Local::HttpServer->start;
  $server->requests;

  my ($response) = post($server->url);

  is_deeply [$response->is_network_error, $response->error =~ /connect/i],
    [1, 1];
};

it 'gives up on a server that never answers within the timeout' => sub {
  my $server = Local::HttpServer->start(undef);

  my $started    = Time::HiRes::time;
  my ($response) = post($server->url, timeout => TIMEOUT);
  my $waited     = Time::HiRes::time - $started;
  $server->stop;

  # The server hangs up after 5 seconds
  is_deeply [$response->is_network_error, $waited >= TIMEOUT && $waited < 3],
    [1, 1];
};

# The transport passes the option http_timeout, the one source of its
# default
it 'has no timeout of its own' => sub {
  like dies { Sentry::Internal::Transport::Delivery::HttpTiny->new },
    qr/\ASentry::Internal::Transport::Delivery::HttpTiny: missing required arguments timeout /;
};

it 'limits the request as a whole, not each read' => sub {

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

it 'limits the TLS handshake' => sub {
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

it 'does not follow redirects' => sub {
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

it 'sends through the proxy of the connection' => sub {
  my $proxy = Local::HttpServer->start(Local::HttpServer->ok);
  local $ENV{http_proxy} = 'http://127.0.0.1:1';

  my ($response)
    = post('http://sentry.example.com/api/1/envelope/',
      http_proxy => $proxy->url);
  my ($request) = $proxy->requests->@*;

  is $response->status, 200;
  like $request, qr{\APOST http://sentry\.example\.com/api/1/envelope/ };
};

it 'reads no proxy of the environment the connection ignores' => sub {
  my $server = Local::HttpServer->start(Local::HttpServer->ok);
  local $ENV{all_proxy} = 'http://127.0.0.1:1';

  my ($response) = post($server->url, http_proxy => '');
  $server->requests;

  is $response->status, 200;
};

it 'verifies certificates' => sub {

  # HTTP::Tiny would not verify by default with this
  local $ENV{PERL_HTTP_TINY_SSL_INSECURE_BY_DEFAULT} = 1;
  my $server = Local::HttpServer->start_tls(Local::HttpServer->ok);

  my ($response) = post($server->url);
  $server->stop;

  is_deeply [$response->is_network_error, $response->error =~ /certificate/],
    [1, 1];
};

it 'trusts the certificates of ca_certs' => sub {
  my $server = Local::HttpServer->start_tls(Local::HttpServer->ok);

  my ($response) = post($server->url, ca_certs => Local::HttpServer->ca_file);
  $server->requests;

  is $response->status, 200;
};

describe 'tells transient failures from final ones' => sub {
  my $transient = sub ($response) {
    return [$response->is_network_error, $response->is_transient];
  };

  it 'a refused connection is transient' => sub {
    my $server = Local::HttpServer->start;
    $server->requests;

    my ($response) = post($server->url);

    is_deeply $transient->($response), [1, !!1];
  };

  it 'a connection closed without response is transient' => sub {
    my $server = Local::HttpServer->start('');

    my ($response) = post($server->url);
    $server->requests;

    is_deeply $transient->($response), [1, !!1];
  };

  it 'a timeout is transient' => sub {
    my $server = Local::HttpServer->start(undef);

    my ($response) = post($server->url, timeout => TIMEOUT);
    $server->stop;

    is_deeply $transient->($response), [1, !!1];
  };

  it 'a certificate it does not trust is final' => sub {
    my $server = Local::HttpServer->start_tls(Local::HttpServer->ok);

    my ($response) = post($server->url);
    $server->stop;

    is_deeply $transient->($response), [1, !!0];
  };

};

my $pauses;

describe 'retrying' => sub {
  before each => sub {
    stub('Sentry::Internal::Random', 'random', sub () {0.5});
    $pauses = stub('Sentry::Internal::Transport::Delivery::HttpTiny',
      'pause_before_retry', sub (@) { });
  };

  # $timeout: of the attempts where the application waits
  sub retry ($timeout = 10) {
    return (
      retry => Sentry::Internal::Transport::Retry->new(timeout => $timeout));
  }

  sub paused () {
    return [map { $_->[1] } $pauses->calls->@*];
  }

  sub statuses (@responses) {
    return [map { $_->status // $_->is_transient } @responses];
  }

  it 'sends again after a transient failure, on a new connection' => sub {
    my $server = Local::HttpServer->start('', Local::HttpServer->ok);
    my $url    = $server->url;

    my @responses = post_with(delivery($url), $url, 'envelope', retry());

    is_deeply [statuses(@responses), scalar $server->requests->@*, paused()],
      [[200], 2, [0.2]];
  };

  it 'responds with the last failure after one retry' => sub {
    my $server = Local::HttpServer->start('', '', Local::HttpServer->ok);
    my $url    = $server->url;

    my @responses = post_with(delivery($url), $url, 'envelope', retry());
    $server->stop;

    is_deeply [statuses(@responses), paused()], [[!!1], [0.2]];
  };

  # In the sender process
  it 'backs off where the application does not wait' => sub {
    my $server = Local::HttpServer->start('', '', '', Local::HttpServer->ok);
    my $url    = $server->url;

    my @responses
      = post_with(delivery($url, waited => !!0), $url, 'envelope', retry());
    $server->stop;

    is_deeply [statuses(@responses), paused()], [[200], [0.2, 0.4, 0.8]];
  };

  it 'does not retry what Sentry answered' => sub {
    my $server
      = Local::HttpServer->start(
        "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n",
        Local::HttpServer->ok);
    my $url = $server->url;

    my @responses = post_with(delivery($url), $url, 'envelope', retry());
    $server->stop;

    is_deeply [statuses(@responses), paused()], [[503], []];
  };

  it 'does not retry a request without retry' => sub {
    my $server = Local::HttpServer->start('', Local::HttpServer->ok);
    my $url    = $server->url;

    my @responses = post_with(delivery($url), $url);
    $server->stop;

    is_deeply [statuses(@responses), paused()], [[!!1], []];
  };

  it 'does not retry once the pause would end past the deadline' => sub {
    my $server = Local::HttpServer->start('', Local::HttpServer->ok);
    my $url    = $server->url;

    my @responses = post_with(delivery($url), $url, 'envelope', retry(0.1));
    $server->stop;

    is_deeply [statuses(@responses), paused()], [[!!1], []];
  };

  # It sends in the application's process, e.g. when an event is captured
  # in its error handling
  it "leaves the caller's \$@ alone" => sub {
    my $server = Local::HttpServer->start('', Local::HttpServer->ok);
    my $url    = $server->url;

    local $@ = "the application's error\n";
    post_with(delivery($url), $url, 'envelope', retry());
    $server->stop;

    is $@, "the application's error\n";
  };

  it "leaves the caller's \$@ alone when pausing fails" => sub {
    my $server = Local::HttpServer->start('', Local::HttpServer->ok);
    my $url    = $server->url;
    stub('Sentry::Internal::Transport::Delivery::HttpTiny',
      'pause_before_retry', sub (@) { die "no pause\n" });

    my ($errsv, @responses);
    my $stderr = stderr_of {
      local $@ = "the application's error\n";
      @responses = post_with(delivery($url), $url, 'envelope', retry());
      $errsv     = $@;
    };
    $server->stop;

    is_deeply [statuses(@responses), $errsv, $stderr],
      [
        [!!1],
        "the application's error\n",
        "[Sentry::Transport::Delivery::HttpTiny] ERROR: "
        . "Pausing before a retry failed: no pause\n"
      ];
  };

  # The application waits no longer than it would without retries
  it 'ends every attempt by the deadline of the retries' => sub {
    my $server = Local::HttpServer->start(undef);
    my $url    = $server->url;

    my $started   = Time::HiRes::time;
    my @responses = post_with(delivery($url, timeout => 5), $url, 'envelope',
      retry(TIMEOUT));
    my $waited = Time::HiRes::time - $started;
    $server->stop;

    is_deeply [statuses(@responses), $waited >= TIMEOUT && $waited < 3],
      [[!!1], !!1];
  };
};

it 'pauses for real' => sub {
  my $server = Local::HttpServer->start('', Local::HttpServer->ok);
  stub('Sentry::Internal::Random', 'random', sub () {0.5});    # 0.2 seconds
  my $started   = Time::HiRes::time;
  my @responses = post_with(delivery($server->url, waited => !!0),
    $server->url, 'envelope', retry());
  my $paused = Time::HiRes::time - $started;
  $server->stop;

  is_deeply [(map { $_->status } @responses), $paused >= 0.2], [200, !!1];
};

# The sender process reads from its worker meanwhile, and learns when it
# has to be done: shutdown_timeout after the worker ended
it 'pauses with on_pause, ending by the deadline it returns' => sub {
  my $server = Local::HttpServer->start('', Local::HttpServer->ok);
  my $url    = $server->url;
  stub('Sentry::Internal::Random', 'random', sub () {0.5});
  my @paused;
  my $delivery = delivery(
    $url,
    waited   => !!0,
    on_pause => sub ($seconds) {
      push @paused, $seconds;
      return Sentry::Internal::Deadline->after(0);
    }
  );

  my @responses = post_with($delivery, $url, 'envelope', retry());
  my $requests  = scalar $server->requests->@*;
  $server->stop;

  is_deeply [statuses(@responses), \@paused, $requests], [[!!1], [0.2], 1];
};

# Each HTTP::Tiny keeps its connection
it 'uses a client of its own in a forked child' => sub {
  my $server   = Local::HttpServer->start((Local::HttpServer->ok) x 3);
  my $url      = $server->url;
  my $delivery = delivery($url);
  my $made     = spy('HTTP::Tiny', 'new');
  post_with($delivery, $url) for 1 .. 2;
  my $in_parent = scalar $made->calls->@*;
  my $in_child  = in_child(sub {
    post_with($delivery, $url);
    scalar $made->calls->@*;
  });
  $server->stop;

  is_deeply [$in_parent, $in_child], [1, 2];
};

it 'opens a new connection after disconnect' => sub {
  my $server   = Local::HttpServer->start((Local::HttpServer->ok) x 2);
  my $url      = $server->url;
  my $delivery = delivery($url);
  my $made     = spy('HTTP::Tiny', 'new');
  post_with($delivery, $url);
  $delivery->disconnect;
  post_with($delivery, $url);
  $server->stop;

  is scalar $made->calls->@*, 2;
};

it 'closes a connection unused for idle_timeout seconds' => sub {
  my $server
    = Local::HttpServer->start(Local::HttpServer->ok, Local::HttpServer->ok);
  my $url      = $server->url('/api/1/envelope/');
  my $delivery = delivery($url);
  is $delivery->closes_at, undef, 'none before the first request';

  my $clock = Sentry::Test::Clock->freeze(1_000_000);
  post_with($delivery, $url);
  my @closes_at = $delivery->closes_at;
  $clock->advance(29.9);
  $delivery->close_idle;
  push @closes_at, $delivery->closes_at;
  $clock->advance(0.1);
  $delivery->close_idle;

  is_deeply [@closes_at, $delivery->closes_at], [30, 30, undef];
  $server->stop;
};

# Sentry may close an idle connection while the request goes out on it
it 'opens a new connection for a request after idle_timeout' => sub {
  my $server
    = Local::HttpServer->start(Local::HttpServer->ok, Local::HttpServer->ok);
  my $url      = $server->url('/api/1/envelope/');
  my $delivery = delivery($url, idle_timeout => 0);
  my $made     = spy('HTTP::Tiny', 'new');
  post_with($delivery, $url);

  my @responses = post_with($delivery, $url);

  is_deeply [$responses[0]->status, scalar $made->calls->@*], [200, 2];
  $server->stop;
};

runtests;
