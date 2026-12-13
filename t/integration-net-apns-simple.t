use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval {
    require Net::APNS::Simple;
    require Protocol::HTTP2::Server;
    1;
  } or plan skip_all => 'Net::APNS::Simple not installed';
}

use IO::Select ();
use IO::Socket::INET ();
use Local::Mock qw(spy);
use Local::Options qw(with_options);
use Local::Recorded qw(
  attributes_of breadcrumbs http_attributes start_root_span
);
use Local::Scopes qw(fresh_scopes);
use POSIX qw(_exit);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Integration::NetApnsSimple;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# APNs over HTTP/2 without TLS, in a child process: tokens starting with
# "bad" are rejected
sub start_fake_apns() {
  my $listener = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen => 5,
    ReuseAddr => 1,
  ) or die "Cannot listen: $!";

  my $pid = fork // die "Cannot fork: $!";
  return ($listener->sockport, $pid) if $pid;

  local $SIG{ALRM} = sub { _exit(0) };
  alarm 60;
  while (my $connection = $listener->accept) {
    my $server;
    $server = Protocol::HTTP2::Server->new(
      on_request => sub ($stream_id, $headers, $data) {
        my %header = @$headers;
        my $bad = $header{':path'} =~ m{/bad};
        $server->response(
          ':status' => $bad ? 400 : 200,
          stream_id => $stream_id,
          headers => ['apns-id' => "id-$stream_id"],
          $bad ? (data => '{"reason":"BadDeviceToken"}') : (),
        );
      },
    );
    while (1) {
      while (my $frame = $server->next_frame) {
        syswrite $connection, $frame;
      }
      sysread $connection, my $data, 65_536 or last;
      $server->feed($data);
    }
    close $connection;
  }
  _exit(0);
}

# Net::APNS::Simple talking to the fake: without TLS, on the local port
{
  package Local::APNS;
  our @ISA = ('Net::APNS::Simple');
  our $Port;

  sub _socket($self) {
    return $self->{_socket} //= do {
      my $socket = Local::Socket->new(PeerAddr => "127.0.0.1:$Port") or
        die "Cannot connect: $!\n";
      $socket->blocking(0);
      $socket;
    };
  }

  package Local::Socket;
  our @ISA = ('IO::Socket::INET');

  # notify closes with IO::Socket::SSL's arguments
  sub close($self, @) {
    $self->SUPER::close;
  }
}

my ($integration, $transport);

sub with_client(%options) {
  fresh_scopes();
  $integration = Sentry::Integration::NetApnsSimple->new;
  $transport = Sentry::Transport::Memory->new;
  my $client = Sentry::Client->new(options => {
    integrations => [$integration],
    traces_sample_rate => 1,
    transport => $transport,
    %options,
  });
  Sentry::Scope->get_global_scope->set_client($client);
  return;
}
with_client();
$integration->setup_once;

# The spans of the root as [op, name, attributes, status, origin], in the
# order they ended
sub spans($root) {
  Sentry::Internal::Client::Cores->current->send_buffered('span');
  my @spans = map {
    my $attributes = $_->{attributes};
    +{
      $_->%*,
      attributes => {
        map { ($_ => $attributes->{$_}{value}) } keys %$attributes,
      },
    };
  }
    grep { ($_->{parent_span_id} // '') eq $root->span_id }
    $transport->spans->@*;
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        attributes_of($_),
        $_->{status},
        $_->{attributes}{'sentry.origin'},
      ]
    } @spans,
  ];
}

my $url = 'https://api.push.apple.com/3/device/*';

sub request_data(%data) {
  return { url => $url, 'http.request.method' => 'POST', %data };
}

sub request_attributes(%data) {
  return http_attributes(request_data(%data));
}

describe 'Sentry::Integration::NetApnsSimple' => sub {
  my $clock;
  my ($pid, $span, $apns);

  before all => sub { ($Local::APNS::Port, $pid) = start_fake_apns() };
  after all => sub {
    kill TERM => $pid;
    waitpid $pid, 0;
  };

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    with_client();
    $span = start_root_span();
    $apns = Local::APNS->new(bundle_id => 'com.example.app');
  };

  after each => sub { $clock->unfreeze };

  it 'records each notification with the status of its response' => sub {
    my @responses;
    my $record = sub ($headers, $body) { push @responses, [$headers, $body] };
    $apns->prepare(
      'good-token',
      { aps => { alert => 'Hi' } },
      $record,
    )->prepare('bad-token', { aps => { alert => 'Hi' } }, $record);
    $apns->notify;

    my $ok = request_data('http.response.status_code' => 200);
    my $rejected = request_data(
      'http.response.status_code' => 400,
      'apns.reason' => 'BadDeviceToken',
    );
    is_deeply [\@responses, spans($span), breadcrumbs()],
      [
        [
          [[':status' => 200, 'apns-id' => 'id-1'], undef],
          [
            [':status' => 400, 'apns-id' => 'id-3'],
            '{"reason":"BadDeviceToken"}',
          ],
        ],
        [
          [
            'http.client',
            "POST $url",
            http_attributes($ok),
            'ok',
            'auto.http.net_apns_simple',
          ],
          [
            'http.client',
            "POST $url",
            request_attributes(
              'http.response.status_code' => 400,
              'error.type' => 'BadDeviceToken',
            ),
            'error',
            'auto.http.net_apns_simple',
          ],
        ],
        [
          map {
            {
              timestamp => EPOCH,
              type => 'http',
              category => 'http',
              level => $_->[0],
              data => $_->[1],
            }
          } ['info', $ok], ['warning', $rejected],
        ],
      ];
  };

  it 'captures a rejected notification with capture_failed_requests' => sub {
    with_client(capture_failed_requests => 1, failed_request_status_codes => [
      400,
    ]);
    $apns->prepare(
      'good-token',
      { aps => { alert => 'Hi' } },
      sub (@) {},
    )->prepare('bad-token', { aps => { alert => 'Hi' } }, sub (@) {});
    $apns->notify;

    is_deeply
      [
        map {
          [$_->{request}, $_->{contexts}{response}]
        } $transport->events->@*,
      ],
      [
        [
          { method => 'POST', url => $url },
          { type => 'response', status_code => 400 },
        ],
      ];
  };

  it 'names the device token with send_default_pii only' => sub {
    with_client(send_default_pii => 1);
    Sentry::Scope->get_current_scope->set_span($span);
    $apns->development(1);
    $apns->prepare('good-token', {})->notify;

    is spans($span)->[0][1],
      'POST https://api.sandbox.push.apple.com/3/device/good-token';
  };

  it 'adds no headers' => sub {
    my $requests = spy('Protocol::HTTP2::Client', 'request');
    $apns->prepare('good-token', {})->notify;

    my (undef, %sent) = $requests->calls->[-1]->@*;
    is_deeply $sent{headers}, [
      'apns-topic' => 'com.example.app',
      'apns-priority' => 10,
    ];
  };

  it 'finishes the spans when the connection fails' => sub {
    my $closed = IO::Socket::INET->new(LocalAddr => '127.0.0.1', Listen => 1) or
      die $!;
    my $port = $Local::APNS::Port;
    $Local::APNS::Port = $closed->sockport;
    close $closed;
    $apns->prepare('good-token', {});
    my $notified = eval {
      $apns->notify;
      1;
    };
    my $error = $@;
    $Local::APNS::Port = $port;

    # A later notify leaves the finished span alone
    $apns->notify;

    like $error, qr/\ACannot connect: /;
    is_deeply [$notified, spans($span)],
      [
        undef,
        [
          [
            'http.client',
            "POST $url",
            request_attributes(),
            'error',
            'auto.http.net_apns_simple',
          ],
        ],
      ];
  };

  it 'leaves out notifications whose prepare died' => sub {
    my $unencodable = { aps => { alert => \*STDOUT } };
    ok !eval {
      $apns->prepare('bad-token', $unencodable);
      1;
    };
    $apns->prepare('good-token', {})->notify;

    is_deeply spans($span), [
      [
        'http.client',
        "POST $url",
        request_attributes('http.response.status_code' => 200),
        'ok',
        'auto.http.net_apns_simple',
      ],
    ];
  };

  it 'records nothing without a client' => sub {
    Sentry::Scope->get_global_scope->set_client(undef);
    my @responses;
    $apns->prepare('good-token', {}, sub (@response) {
      push @responses, 1;
    })->notify;
    is_deeply [\@responses, spans($span)], [[1], []];
  };
};

runtests;
