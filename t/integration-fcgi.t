use FindBin                             ();
use Sentry::Instrumentation::HttpClient ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  for my $module (qw(FCGI CGI::Fast)) {
    eval "require $module; 1"
      or Test::More::plan(skip_all => "$module is not installed");
  }
}

use File::Temp qw(tempdir);
use IO::Handle ();
use IO::Select ();
use IO::Socket::INET;
use Local::HttpServer;
use Sentry::Test::Server;
use Local::Mock qw(stub);
use Local::Wait qw(wait_until);
use Mock::Sentry::Delivery;
use POSIX                  ();
use Scalar::Util           qw(weaken);
use Sentry::Internal::JSON qw(decode_json encode_json);
use Sentry::DSN;
use Sentry::Integration::CGIApplication;
use Sentry::SDK;
use Sentry::Transport::Http;
use Time::HiRes qw(time);
use Try::Tiny   ();

# A FastCGI worker in a child process, spoken to over the FastCGI protocol
# like a web server does

use constant {
  FCGI_BEGIN_REQUEST => 1,
  FCGI_END_REQUEST   => 3,
  FCGI_PARAMS        => 4,
  FCGI_STDIN         => 5,
  FCGI_STDOUT        => 6,
  FCGI_RESPONDER     => 1,
};

{

  package My::App;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes([qw(hello renamed quiet own_header dies error)]);
  }

  # A failing check (e.g. of a session) sends to an error page
  sub cgiapp_prerun ($self, $rm) {
    Try::Tiny::try { die "denied\n" if $self->query->param('deny') }
    Try::Tiny::catch { $self->prerun_mode('error') };
  }

  sub error ($self) {'error'}
  sub dies  ($self) { die "oops\n" }

  sub own_header ($self) {
    $self->header_type('none');
    return "Status: 404 Not Found\r\nContent-Type: text/plain\r\n\r\nmissing";
  }

  sub renamed ($self) {
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_transaction_name('GET My::Page');
    });
    Sentry::SDK->capture_message('renamed');
    return 'renamed';
  }

  sub quiet ($self) { return "quiet" }

  sub hello ($self) {
    Sentry::SDK->set_user({ id => $self->query->param('user') })
      if $self->query->param('user');
    Sentry::SDK->capture_message('hello');
    return 'hello';
  }
}

my $dir = tempdir(CLEANUP => 1);

# The bodies of the logs Sentry got, per envelope
sub log_batches ($sentry) {
  return [map { [map { $_->{body} } $_->payload->{items}->@*] }
    grep { $_->type eq 'log' } map { $_->items->@* } $sentry->envelopes->@*];
}

# Each envelope the worker sends, with the time it was sent
sub sent () {
  open my $fh, '<', "$dir/sent" or return [];
  return [map { decode_json($_) } <$fh>];
}

# Serves $count requests with $serve in a forked worker, which sends to a
# mock that records the time of sending
sub start_worker ($count, $serve, %options) {
  my $listen = IO::Socket::INET->new(
    Listen    => 5,
    LocalAddr => '127.0.0.1',
    ReuseAddr => 1
  ) or die "listen: $!";
  my $port = $listen->sockport;
  close $listen;

  my $pid = fork // die "fork: $!";
  return ($pid, $port) if $pid;

  my $sender = Mock::Sentry::Delivery->new;
  my $send   = \&Mock::Sentry::Delivery::send;
  no warnings 'redefine';
  *Mock::Sentry::Delivery::send = sub ($self, $request) {
    my $taken = $self->$send($request);
    open my $fh, '>>', "$dir/sent" or die $!;
    for my $sent ($self->requests->[-1]) {
      print {$fh} encode_json({
        time => time,
        type => $sent->{envelope}{items}[0]{header}{type},
        body => $sent->{body},
        }),
        "\n";
    }
    close $fh;
    return $taken;
  };
  my %sdk_options = (
    traces_sample_rate => 1,
    defined $options{release} ? (release => $options{release}) : (),
    transport => Sentry::Transport::Http->new(
      dsn           => Sentry::DSN->parse('https://key@example.com/1')->value,
      delivery      => $sender,
      loop_delivery => $sender->loop,
      background_sender => 0,
    ),
  );
  if ($options{init_in_request}) { $options{init_in_request}->(\%sdk_options) }
  else                           { Sentry::SDK->init(\%sdk_options) }

  my $socket = FCGI::OpenSocket("127.0.0.1:$port", 5);
  $serve->($socket, $count);
  POSIX::_exit(0);
}

sub record ($type, $content) {
  return pack('CCnnCx', 1, $type, 1, length $content, 0) . $content;
}

sub pairs (%params) {
  return join '',
    map { pack('CC', length $_, length $params{$_}) . $_ . $params{$_} }
    sort keys %params;
}

# Sends a request, returns the response and when its end arrived
sub fastcgi_request ($port, %params) {
  my $socket = wait_until(sub { IO::Socket::INET->new("127.0.0.1:$port") }, 5)
    or die "worker not listening\n";
  print {$socket} record(FCGI_BEGIN_REQUEST, pack('nCx5', FCGI_RESPONDER, 0)),
    record(FCGI_PARAMS, pairs(%params)), record(FCGI_PARAMS, ''),
    record(FCGI_STDIN, '');

  my $response = '';
  while (read($socket, my $header, 8) == 8) {
    my ($type, $length, $padding) = (unpack 'CCnnCx', $header)[1, 3, 4];
    read $socket, my $content, $length + $padding;
    return ($response, time) if $type == FCGI_END_REQUEST;
    $response .= substr $content, 0, $length if $type == FCGI_STDOUT;
  }
  die "no end of the request\n";
}

# My::App in a CGI::Fast loop
sub serve_cgi_fast ($socket, $count) {
  local $ENV{FCGI_SOCKET_PATH} = undef;
  CGI::Fast->file_handles({ fcgi_input_file_handle => \*STDIN });
  $CGI::Fast::Ext_Request
    = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV, $socket);
  while ($count-- && (my $q = CGI::Fast->new)) {
    My::App->new(QUERY => $q)->run;
  }
  $CGI::Fast::Ext_Request->Finish;
  return;
}

# What was sent: events, and the spans of span envelopes one by one, the
# root spans (of requests) as root_span
sub summaries () {
  return [map { summaries_of($_) } sent->@*];
}

sub summaries_of ($sent) {
  return $sent->{type} eq 'span' ? span_summaries($sent) : event_summary($sent);
}

sub event_summary ($sent) {
  my $body = $sent->{body};
  return {
    type   => $sent->{type},
    name   => $body->{transaction},
    source => undef,
    status => undef,
    user   => $body->{user},
    url    => $body->{request}{url},
  };
}

sub span_summaries ($sent) {
  return map {
    my $attributes = $_->{attributes};
    my %value = map { ($_ => $attributes->{$_}{value}) } keys $attributes->%*;
    +{
      type   => $_->{is_segment} ? 'root_span' : 'span',
      name   => $_->{name},
      source => $value{'sentry.segment.name.source'},
      status => $_->{status},
      user   => defined $value{'user.id'} ? { id => $value{'user.id'} } : undef,
      url    => $value{'url.full'},
    }
  } $sent->{body}{items}->@*;
}

# The root spans sent (of requests) with plain attribute values, and the
# number of spans sent with each in its envelope (its trace)
sub root_spans () {
  return [
    map {
      my @items = $_->{body}{items}->@*;
      map {
        my $attributes = $_->{attributes};
        +{
          $_->%*,
          attributes =>
            { map { ($_ => $attributes->{$_}{value}) } keys $attributes->%* },
          spans_in_envelope => scalar @items,
        }
      } grep { $_->{is_segment} } @items
    } grep { $_->{type} eq 'span' } sent->@*
  ];
}

my %request = (
  REQUEST_METHOD    => 'GET',
  REQUEST_URI       => '/app.fcgi?user=jane',
  SCRIPT_NAME       => '/app.fcgi',
  QUERY_STRING      => 'user=jane',
  HTTP_HOST         => 'example.com',
  SERVER_NAME       => 'example.com',
  SERVER_PORT       => 80,
  GATEWAY_INTERFACE => 'CGI/1.1',
);

describe 'Sentry::Integration::FCGI' => sub {
  before each => sub {
    unlink "$dir/sent";
  };

  # Also the manager of a process pool, which serves no request: its
  # release health is that of the requests. In a process of its own, as
  # the integration is installed once per process.
  it 'tells that the process runs a web application' => sub {
    my $code = <<~'PERL';
      use FCGI;
      use Sentry::Internal::Runtime;
      use Sentry::SDK;
      use Sentry::Transport::Memory;
      my $before = Sentry::Internal::Runtime->is_web_application;
      Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
      print $before ? 1 : 0, Sentry::Internal::Runtime->is_web_application ? 1 : 0;
      PERL
    open my $child, '-|', $^X, (map {"-I$_"} grep { !ref } @INC), '-e', $code
      or die "Cannot run perl: $!";
    my $output = do { local $/ = undef; readline $child };
    close $child;

    is_deeply [$output, $?], ['01', 0];
  };

  it 'gives each request of an FCGI loop a root span, sent after it' => sub {
    my ($pid, $port) = start_worker(
      2,
      sub ($socket, $count) {
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        while ($count-- && $fcgi->Accept >= 0) {
          Sentry::SDK->set_user({ id => 'jane' }) if $env{QUERY_STRING};
          Sentry::SDK->capture_message('in request');
          print "Content-Type: text/plain\r\n\r\nok";
        }
        $fcgi->Finish;
      }
    );
    my (undef, $first_end) = fastcgi_request($port, %request);
    fastcgi_request(
      $port, %request,
      REQUEST_URI  => '/app.fcgi',
      QUERY_STRING => ''
    );
    waitpid $pid, 0;

    is_deeply [
      summaries,
      (sent->[0]{time} >= $first_end ? 'after the response' : 'before'),
      ],
      [
        [
          {
            type   => 'event',
            name   => 'GET /app.fcgi',
            source => undef,
            status => undef,
            user   => { id => 'jane' },
            url    => 'http://example.com/app.fcgi',
          },
          {
            type   => 'root_span',
            name   => 'GET /app.fcgi',
            source => 'url',
            status => 'ok',
            user   => { id => 'jane' },
            url    => 'http://example.com/app.fcgi',
          },
          {
            type   => 'event',
            name   => 'GET /app.fcgi',
            source => undef,
            status => undef,
            user   => undef,
            url    => 'http://example.com/app.fcgi',
          },
          {
            type   => 'root_span',
            name   => 'GET /app.fcgi',
            source => 'url',
            status => 'ok',
            user   => undef,
            url    => 'http://example.com/app.fcgi',
          },
        ],
        'after the response'
      ];
  };

  # The root span of a request ends with it (at the next Accept), which
  # sends its trace: the spans of a request do not wait for the worker to
  # exit, nor for a batch
  it 'sends the spans of a request when it ends, with its session' => sub {
    my ($pid, $port) = start_worker(
      2,
      sub ($socket, $count) {
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        while ($count-- && $fcgi->Accept >= 0) {
          my $span = Sentry::SDK->start_span({
            name => 'SELECT 1', attributes => { 'sentry.op' => 'db' }, });
          $span->end;
          print "Content-Type: text/plain\r\n\r\nok";
        }
        $fcgi->Finish;
        Sentry::SDK->flush;    # the worker leaves with POSIX::_exit
      },
      release => 'shop@1',
    );
    my (undef, $first_end)  = fastcgi_request($port, %request);
    my (undef, $second_end) = fastcgi_request($port, %request);
    waitpid $pid, 0;

    my $spans = [grep { $_->{type} eq 'span' } sent->@*];
    my ($sessions) = grep { $_->{type} eq 'sessions' } sent->@*;
    is_deeply [
      (
        map {
          my $items = $_->{body}{items};
          [
            (map { [$_->{name}, !!$_->{is_segment}] } $items->@*),
            $items->[0]{parent_span_id} eq $items->[1]{span_id},
          ]
        } $spans->@*
      ),
      $spans->[0]{time} >= $first_end && $spans->[0]{time} < $second_end,
      [map { $_->{exited} } $sessions->{body}{aggregates}->@*],
      ],
      [
        [['SELECT 1', !!0], ['GET /app.fcgi', !!1], !!1],
        [['SELECT 1', !!0], ['GET /app.fcgi', !!1], !!1],
        !!1,
        [2],
      ];
  };

  it 'ends requests with the status of the CGI header printed' => sub {
    my ($pid, $port) = start_worker(
      4,
      sub ($socket, $count) {
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        my @responses = (
          sub {
            print "Status: 404 Not Found\r\nContent-Type: text/plain\r\n",
              "\r\nnot found";
          },
          sub { syswrite STDOUT, "xStatus: 503\n\nbusy", 15, 1 },
          sub {
            print "HTTP/1.1 403 Forbidden\r\n";
            print "Content-Type: text/plain\r\n\r\nno";
          },
          sub { print "Location: /elsewhere\r\n\r\n" },
        );
        while ($count-- && $fcgi->Accept >= 0) {
          (shift @responses)->();
        }
        $fcgi->Finish;
      }
    );
    fastcgi_request($port, %request) for 1 .. 4;
    waitpid $pid, 0;

    is_deeply [
      map { [$_->{status}, $_->{attributes}{'http.response.status_code'}] }
        root_spans->@*
    ], [['error', 404], ['error', 503], ['error', 403], ['ok', undef]];
  };

  it 'leaves the scopes of a request whatever the client is by then' => sub {
    my ($pid, $port) = start_worker(
      1,
      sub ($socket, $count) {
        my $process_scope = Sentry::SDK->get_isolation_scope;
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        $fcgi->Accept;
        Sentry::SDK->init({});
        print "Content-Type: text/plain\r\n\r\nok";
        $fcgi->Finish;
        open my $fh, '>', "$dir/left" or die $!;
        print {$fh} Sentry::SDK->get_isolation_scope == $process_scope
          ? 1
          : 0;
      }
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    open my $fh, '<', "$dir/left" or die $!;
    is scalar <$fh>, 1;
  };

  it 'leaves the scopes of a request it failed to begin' => sub {
    my ($pid, $port) = start_worker(
      1,
      sub ($socket, $count) {
        my $process_scope = Sentry::SDK->get_isolation_scope;
        stub('Sentry::Instrumentation::Web::Request',
          'begin', sub (@) { die "begin failed\n" });
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        $fcgi->Accept;
        my $accepted = Sentry::SDK->get_isolation_scope == $process_scope;
        print "Content-Type: text/plain\r\n\r\nok";
        $fcgi->Finish;
        open my $fh, '>', "$dir/left" or die $!;
        print {$fh} join ',', map { $_ ? 1 : 0 } $accepted,
          Sentry::SDK->get_isolation_scope == $process_scope;
      }
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    open my $fh, '<', "$dir/left" or die $!;
    is scalar <$fh>, '1,1';
  };

  it 'sends the last request of a loop left without Finish' => sub {
    my ($pid, $port) = start_worker(
      1,
      sub ($socket, $count) {
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        $fcgi->Accept;
        print "Content-Type: text/plain\r\n\r\nok";
        exit;
      }
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type name)}] } summaries->@*],
      [['root_span', 'GET /app.fcgi']];
  };

  it 'gives traces_sampler the request' => sub {
    my $sampler = sub ($context) {
      open my $fh, '>>', "$dir/sampled" or die $!;
      print {$fh} encode_json({
        map  { ($_ => $context->{$_}) }
        grep {/\A(?:url|http\.request)\./} keys $context->%*
        }),
        "\n";
      return 0;
    };
    my ($pid, $port) = start_worker(
      1,
      sub ($socket, $count) {
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        $fcgi->Accept;
        print "Content-Type: text/plain\r\n\r\nok";
        $fcgi->Finish;
      },
      init_in_request => sub ($options) {
        Sentry::SDK->init({
          $options->%*,
          traces_sample_rate => undef,
          traces_sampler     => $sampler
        });
      },
    );
    fastcgi_request($port, %request, HTTP_X_PROBE => 'health');
    waitpid $pid, 0;
    open my $fh, '<', "$dir/sampled" or die $!;

    is_deeply [map { decode_json($_) } <$fh>],
      [{
        'url.full'                    => 'http://example.com/app.fcgi',
        'url.path'                    => '/app.fcgi',
        'url.scheme'                  => 'http',
        'url.query'                   => 'user=jane',
        'http.request.method'         => 'GET',
        'http.request.header.host'    => ['example.com'],
        'http.request.header.x-probe' => ['health'],
      }];
  };

  it 'names requests of methods it does not know _OTHER' => sub {
    my ($pid, $port) = start_worker(
      1,
      sub ($socket, $count) {
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        $fcgi->Accept;
        print "Content-Type: text/plain\r\n\r\nok";
        exit;
      }
    );
    fastcgi_request($port, %request, REQUEST_METHOD => 'FOO');
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type name)}] } summaries->@*],
      [['root_span', '_OTHER /app.fcgi']];
  };

  it 'sends the last request of a loop that dropped its request object' =>
    sub {
      my ($pid, $port) = start_worker(
        1,
        sub ($socket, $count) {
          {
            my $fcgi
            = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
            $fcgi->Accept;
            print "Content-Type: text/plain\r\n\r\nok";
          }
          exit;
        }
      );
      my ($response) = fastcgi_request($port, %request);
      waitpid $pid, 0;

      is_deeply [$response =~ /(ok)\z/,
      map { [$_->@{qw(type name)}] } summaries->@*],
      ['ok', ['root_span', 'GET /app.fcgi']];
    };

  it 'ends requests whose object the loop drops without Finish' => sub {
    my ($pid, $port) = start_worker(
      2,
      sub ($socket, $count) {
        while ($count--) {
          my $fcgi
            = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
          last                                    if $fcgi->Accept < 0;
          Sentry::SDK->set_user({ id => 'jane' }) if $env{QUERY_STRING};
          Sentry::SDK->capture_message('in request');
          print "Content-Type: text/plain\r\n\r\nok";
        }
      }
    );
    fastcgi_request($port, %request);
    fastcgi_request($port, %request, QUERY_STRING => '');
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type user)}] } summaries->@*],
      [
        ['event',     { id => 'jane' }],
        ['root_span', { id => 'jane' }],
        ['event',     undef],
        ['root_span', undef],
      ];
  };

  # The SDK initialized in the first request, which has an environment of
  # its own: it can be told apart from the process, but not be traced
  it 'keeps a request with its own environment apart if it cannot trace it' =>
    sub {
      my ($pid, $port) = start_worker(
        2,
        sub ($socket, $count) {
          my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
          while ($count-- && $fcgi->Accept >= 0) {
            Sentry::SDK->init({ traces_sample_rate => 1 })
            if !Sentry::SDK->get_client->is_active;
            Sentry::SDK->set_user({ id => 'jane' }) if $env{QUERY_STRING};
            Sentry::SDK->capture_message('in request');
            print "Content-Type: text/plain\r\n\r\nok";
          }
          $fcgi->Finish;
        },
        init_in_request => sub ($options) {
          my $init = \&Sentry::SDK::init;
          no warnings 'redefine';
          *Sentry::SDK::init = sub ($class, $) { $class->$init($options) };
        },
      );
      fastcgi_request($port, %request);
      fastcgi_request($port, %request, QUERY_STRING => '');
      waitpid $pid, 0;

      is_deeply [map { [$_->@{qw(type user url)}] } summaries->@*],
      [
        ['event',     { id => 'jane' }, undef],
        ['event',     undef,            'http://example.com/app.fcgi'],
        ['root_span', undef,            'http://example.com/app.fcgi'],
      ];
    };

  # Nothing tells that request while it lasts: only the request object's
  # environment once the loop uses it again
  it 'undoes what a request with handles of its own set at init' => sub {
    my ($pid, $port) = start_worker(
      2,
      sub ($socket, $count) {
        my ($in, $out, $err) = map { IO::Handle->new } 1 .. 3;
        my $fcgi = FCGI::Request($in, $out, $err, \my %env, $socket);
        while ($count-- && $fcgi->Accept >= 0) {
          Sentry::SDK->init({ traces_sample_rate => 1 })
            if !Sentry::SDK->get_client->is_active;
          Sentry::SDK->set_user({ id => 'jane' }) if $env{QUERY_STRING};
          Sentry::SDK->capture_message('in request');
          print {$out} "Content-Type: text/plain\r\n\r\nok";
        }
        $fcgi->Finish;

        # Undone, the scopes are the process's again: outside of units of
        # work, each failure counts
        my $http = Sentry::Instrumentation::HttpClient->new(origin => 'test');
        my $fail = sub {
          $http->record_response(
            undef,
            $http->request(GET => 'https://api.example.com/'),
            status => 502
          );
        };
        $fail->();
        $fail->();
      },
      init_in_request => sub ($options) {
        my $init = \&Sentry::SDK::init;
        no warnings 'redefine';
        *Sentry::SDK::init = sub ($class, $) { $class->$init($options) };
      },
    );
    fastcgi_request($port, %request);
    fastcgi_request($port, %request, QUERY_STRING => '');
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type user url)}] } summaries->@*],
      [
        ['event',     { id => 'jane' }, undef],
        ['event',     undef,            'http://example.com/app.fcgi'],
        ['root_span', undef,            'http://example.com/app.fcgi'],
        (['event', undef, 'https://api.example.com/']) x 2,
      ];
  };

  # Run as CGI, the request is in %ENV before the loop: what the process
  # sets after init is the request's
  it 'keeps the scopes of a loop run as CGI' => sub {
    my $code = <<~'PERL';
      use FCGI;
      use Sentry::SDK;
      Sentry::SDK->init({ dsn => 'http://key@127.0.0.1:9/1' });
      Sentry::SDK->set_tag(server => 'web1');
      my $request = FCGI::Request();
      while ($request->Accept >= 0) {
        print Sentry::SDK->get_isolation_scope->tags->{server} // 'none';
        last;
      }
      PERL
    local %ENV = (%ENV, REQUEST_METHOD => 'GET');
    open my $out, '-|', $^X, (map {"-I$_"} grep { !ref } @INC), '-e', $code
      or die "perl: $!";

    is do { local $/; <$out> }, 'web1';
  };

  it 'leaves the request to the process serving it' => sub {
    my ($pid, $port) = start_worker(
      1,
      sub ($socket, $count) {
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        $fcgi->Accept;
        my $child = fork // die "fork: $!";
        exit if !$child;
        waitpid $child, 0;
        print "Content-Type: text/plain\r\n\r\nok";
        $fcgi->Finish;
      }
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type name)}] } summaries->@*],
      [['root_span', 'GET /app.fcgi']];
  };

  it 'leaves the request to its process if a child finishes it' => sub {
    my ($pid, $port) = start_worker(
      1,
      sub ($socket, $count) {
        local $SIG{PIPE} = 'IGNORE';    # the client may be gone
        my $fcgi
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \my %env, $socket);
        $fcgi->Accept;
        my $child = fork // die "fork: $!";
        if (!$child) {
          $fcgi->Finish;
          POSIX::_exit(0);
        }
        waitpid $child, 0;
        print "Content-Type: text/plain\r\n\r\nok";
        $fcgi->Finish;
      }
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type name)}] } summaries->@*],
      [['root_span', 'GET /app.fcgi']];
  };

  it 'lets a CGI::Application in a CGI::Fast loop adopt the request' => sub {
    my ($pid, $port) = start_worker(1, \&serve_cgi_fast);
    my ($response) = fastcgi_request($port, %request);
    waitpid $pid, 0;

    is_deeply [
      $response =~ /(hello)\z/,
      map { [$_->@{qw(type name source status user)}] } summaries->@*
      ],
      [
        'hello',
        ['event',     'GET My::App#hello', undef, undef,      { id => 'jane' }],
        ['root_span', 'GET My::App#hello', 'component', 'ok', { id => 'jane' }],
      ];
  };
  # The FCGI integration starts the request, CGI::Application adopts it: a
  # new application object per request, the SDK initialized by the plugin
  # in the first one, %ENV reset and failures answered by the loop
  it 'gives the root span the run mode method that ran' => sub {
    my ($pid, $port) = start_worker(
      4,
      sub ($socket, $count) {
        my %process = %ENV;
        local $ENV{FCGI_SOCKET_PATH} = undef;
        CGI::Fast->file_handles({ fcgi_input_file_handle => \*STDIN });
        $CGI::Fast::Ext_Request
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV, $socket);
        while ($count-- && (my $q = CGI::Fast->new)) {
          Try::Tiny::try { My::App->new(QUERY => $q)->run }
          Try::Tiny::catch { print $q->header(-status => 500) };
        } continue {
          %ENV = %process;
        }
        $CGI::Fast::Ext_Request->Finish;
      },
      init_in_request => sub ($options) {
        require CGI::Application::Plugin::Sentry;
        My::App->add_callback(
          init => sub ($c, @) { $c->param(sentry_options => $options) });
      },
    );
    fastcgi_request($port, %request, QUERY_STRING => $_)
      for 'rm=hello', 'rm=quiet', 'rm=quiet&deny=1', 'rm=dies';
    waitpid $pid, 0;

    is_deeply [
      map { [
        $_->{name}, $_->{status},
        $_->{attributes}->@{qw(sentry.origin code.function.name)}
      ] } root_spans->@*
      ],
      [
        map { [
          "GET My::App#$_->[0]",       $_->[1],
          'auto.http.cgi_application', "My::App::$_->[0]"
        ] } [hello => 'ok'],
        [quiet => 'ok'],
        [error => 'ok'],
        [dies  => 'error'],
      ];
  };

  it 'drops a request whose route ignore_spans names, not its errors' => sub {
    my ($pid, $port) = start_worker(
      1,
      \&serve_cgi_fast,
      init_in_request => sub ($options) {
        Sentry::SDK->init({
          $options->%*,
          ignore_spans => ['/internal/'],
          integrations => [
            Sentry::Integration::CGIApplication->new(
              route => sub ($app) {'/internal/:page'}
            )
          ],
        });
      },
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type name)}] } summaries->@*],
      [['event', 'GET /internal/:page']];
  };

  it 'keeps the name a CGI::Application in a CGI::Fast loop gave' => sub {
    my ($pid, $port) = start_worker(1, \&serve_cgi_fast);
    fastcgi_request($port, %request, QUERY_STRING => 'rm=renamed');
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type name source)}] } summaries->@*],
      [
        ['event',     'GET My::Page', undef],
        ['root_span', 'GET My::Page', 'custom'],
      ];
  };

  # As applications do: `weaken $c` in cgiapp_init, so that the callbacks
  # do not keep the object alive. Its callbacks see the transaction while it
  # lives, as the loop's next Accept, which ends the request, comes after.
  it 'ends the root span of a CGI::Application while it lives' => sub {
    my ($pid, $port) = start_worker(
      1,
      \&serve_cgi_fast,
      init_in_request => sub ($options) {
        require CGI::Application::Plugin::Sentry;
        My::App->add_callback(
          init => sub ($c, @) {
            weaken $c;
            $c->param(
              sentry_options => {
                $options->%*,
                before_send => sub ($event, $hint) {
                  $event->{tags}{user} = $c->query->param('user');
                  $event->{tags}{hint} = ref $hint->{cgiapp};
                  return $event;
                },
              }
            );
          }
        );
      },
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    # before_send is for events, as are tags
    my ($root) = root_spans->@*;
    is_deeply [
      (map { $_->{body}{tags} } grep { $_->{type} eq 'event' } sent->@*),
      {
        map { ($_ => $root->{attributes}{$_}) }
          qw(runmode cgiapp.class http.response.status_code user hint)
      }
      ],
      [
        {
          user           => 'jane',
          hint           => 'My::App',
          runmode        => 'hello',
          'cgiapp.class' => 'My::App',
        },
        {
          runmode                     => undef,
          'cgiapp.class'              => undef,
          'http.response.status_code' => 200,
          user                        => undef,
          hint                        => undef,
        },
      ];
  };

  it 'ends a CGI::Application printing its own header with its status' =>
    sub {
      my ($pid, $port) = start_worker(1, \&serve_cgi_fast);
      my ($response)
      = fastcgi_request($port, %request, QUERY_STRING => 'rm=own_header');
      waitpid $pid, 0;

      is_deeply [
        $response =~ /(missing)\z/,
        map { [$_->@{qw(type name status)}] } summaries->@*
      ],
      ['missing', ['root_span', 'GET My::App#own_header', 'error']];
    };

  # Loops that restore the process's environment after each request: the
  # transaction is sent at the next Accept, when the request's is gone
  it 'describes requests of a loop that resets %ENV after each one' => sub {
    my ($pid, $port) = start_worker(
      2,
      sub ($socket, $count) {
        my %process = %ENV;
        local $ENV{FCGI_SOCKET_PATH} = undef;
        CGI::Fast->file_handles({ fcgi_input_file_handle => \*STDIN });
        $CGI::Fast::Ext_Request
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV, $socket);
        while ($count-- && (my $q = CGI::Fast->new)) {
          My::App->new(QUERY => $q)->run;
        } continue {
          %ENV = %process;
        }
        $CGI::Fast::Ext_Request->Finish;
      }
    );
    # Only a transaction: no event read the request data while it lasted
    fastcgi_request(
      $port, %request,
      QUERY_STRING    => 'rm=quiet',
      HTTP_USER_AGENT => 'test/1.0'
    );
    fastcgi_request($port, %request);
    waitpid $pid, 0;

    my %quiet = (
      method       => 'GET',
      url          => 'http://example.com/app.fcgi',
      query_string => { rm   => 'quiet' },
      headers      => { Host => 'example.com', 'User-Agent' => 'test/1.0' },
    );
    my %hello = (
      %quiet,
      query_string => { user => 'jane' },
      headers      => { Host => 'example.com' },
    );
    my @request_attributes = qw(url.full http.request.method url.query
      http.request.header.host http.request.header.user-agent
      user_agent.original);
    is_deeply [
      (map { $_->{body}{request} } grep { $_->{type} eq 'event' } sent->@*),
      map {
        my $attributes = $_->{attributes};
        +{ map { ($_ => $attributes->{$_}) } @request_attributes }
      } root_spans->@*
      ],
      [
        { %hello, env => { SERVER_NAME => 'example.com', SERVER_PORT => 80 } },
        {
          'url.full'                       => 'http://example.com/app.fcgi',
          'http.request.method'            => 'GET',
          'url.query'                      => 'rm=quiet',
          'http.request.header.host'       => ['example.com'],
          'http.request.header.user-agent' => ['test/1.0'],
          'user_agent.original'            => 'test/1.0',
        },
        {
          'url.full'                       => 'http://example.com/app.fcgi',
          'http.request.method'            => 'GET',
          'url.query'                      => 'user=jane',
          'http.request.header.host'       => ['example.com'],
          'http.request.header.user-agent' => undef,
          'user_agent.original'            => undef,
        },
      ];
  };

  # The plugin initializes the SDK in the first request, which the loop
  # accepted before: it is served like the following ones
  it 'sends the events of the request that initialized the SDK after it' =>
    sub {
      my ($pid, $port) = start_worker(
        1,
        sub ($socket, $count) {
          local $ENV{FCGI_SOCKET_PATH} = undef;
          CGI::Fast->file_handles({ fcgi_input_file_handle => \*STDIN });
          $CGI::Fast::Ext_Request
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV, $socket);
          while ($count-- && (my $q = CGI::Fast->new)) {
            My::App->new(QUERY => $q)->run;
          }
          $CGI::Fast::Ext_Request->Finish;
        },
        init_in_request => sub ($options) {
          require CGI::Application::Plugin::Sentry;
          My::App->add_callback(
            init => sub ($c, @) { $c->param(sentry_options => $options) });
        },
      );
      my ($response, $end) = fastcgi_request($port, %request);
      waitpid $pid, 0;

      is_deeply [
        $response =~ /(hello)\z/,
        (sent->[0]{time} >= $end ? 'after the response' : 'before'),
        map { [$_->@{qw(type name status user)}] } summaries->@*
      ],
      [
        'hello',
        'after the response',
        ['event',     'GET My::App#hello', undef, { id => 'jane' }],
        ['root_span', 'GET My::App#hello', 'ok',  { id => 'jane' }],
      ];
    };

  # An application loop as frameworks around CGI::Application run it: an
  # application object per request, its failures caught and answered with
  # a 500, %ENV restored after each request, the SDK initialized by the
  # plugin in the first one. The request began without client: what its
  # end does (its logs, its span) needs the client init made meanwhile.
  it 'ends the request that initialized the SDK with the client of init' =>
    sub {
      my ($pid, $port) = start_worker(
        2,
        sub ($socket, $count) {
          local $ENV{FCGI_SOCKET_PATH} = undef;
          my %process_env = %ENV;
          CGI::Fast->file_handles({ fcgi_input_file_handle => \*STDIN });
          $CGI::Fast::Ext_Request
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV, $socket);
          while ($count-- && (my $q = CGI::Fast->new)) {
            Try::Tiny::try { My::App->new(QUERY => $q)->run }
            Try::Tiny::catch { print "Status: 500\r\n\r\nfailed" };
            %ENV = %process_env;
          }
          $CGI::Fast::Ext_Request->Finish;
        },
        init_in_request => sub ($options) {
          require CGI::Application::Plugin::Sentry;
          My::App->add_callback(
            init => sub ($c, @) {
              $c->param(sentry_options => $options);
            }
          );
          My::App->add_callback(
            prerun => sub ($c, @) {
              Sentry::SDK->logger->info('run mode ' . $c->get_current_runmode);
            }
          );
        },
      );
      my ($failed) = fastcgi_request(
        $port, %request,
        REQUEST_URI  => '/app.fcgi?rm=dies',
        QUERY_STRING => 'rm=dies'
      );
      my ($hello) = fastcgi_request($port, %request);
      waitpid $pid, 0;

      # The logs of a request are sent as it ends, before the next one
      is_deeply [
        $failed =~ /(Status: 500|failed)/g,
        $hello  =~ /(hello)\z/,
        map {
          my $sent = $_;
          $sent->{type} eq 'log'
          ? [log => map { $_->{body} } $sent->{body}{items}->@*]
          : map { [$_->@{qw(type name status)}] }
          summaries_of($sent)
        } sent->@*
      ],
      [
        'Status: 500',
        'failed',
        'hello',
        ['event',     'GET My::App#dies', undef],
        ['root_span', 'GET My::App#dies', 'error'],
        [log => 'run mode dies'],
        ['event',     'GET My::App#hello', undef],
        ['root_span', 'GET My::App#hello', 'ok'],
        [log => 'run mode hello'],
      ];
    };

  # Each worker hands its events to a sender process of its own: neither the
  # response nor the next request waits for Sentry
  it 'serves the next request while a sender process sends' => sub {

    # Sentry answers only once the test has all responses
    my $sentry = Local::HttpServer->start((Local::HttpServer->deferred) x 3);
    my $listen = IO::Socket::INET->new(
      Listen    => 5,
      LocalAddr => '127.0.0.1',
      ReuseAddr => 1
    ) or die "listen: $!";
    my $port = $listen->sockport;
    close $listen;

    my $pid = fork // die "fork: $!";
    if (!$pid) {
      Sentry::SDK->init({
        dsn                 => 'http://key@127.0.0.1:' . $sentry->port . '/1',
        send_client_reports => 0,

        # Longer than the server defers: a worker waiting for Sentry would
        # take 30 seconds for the first request
        http_timeout => 60,

        # The worker leaves without END blocks
        shutdown_timeout => 10,
      });
      serve_cgi_fast(FCGI::OpenSocket("127.0.0.1:$port", 5), 3);
      POSIX::_exit(0);
    }

    my $start = time;
    my @responses
      = map { (fastcgi_request($port, %request))[0] =~ /(hello)\z/ } 1 .. 3;
    my $seconds = time - $start;
    $sentry->answer;
    waitpid $pid, 0;

    is_deeply [
      \@responses,
      $seconds < 10,
      [map {/"message":"(\w+)"/} $sentry->requests->@*]
      ],
      [[qw(hello hello hello)], 1, [qw(hello hello hello)]];
  };

  # Without sender process nothing would send them while the worker waits
  # for its next request
  it 'sends the logs of each request as it ends without sender process' =>
    sub {
      my ($pid, $port) = start_worker(
        2,
        sub ($socket, $count) {
          my $request
          = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV, $socket);
          for my $number (1 .. $count) {
            $request->Accept >= 0 or last;
            Sentry::SDK->logger->info("request $number");
            print "Content-Type: text/plain\r\n\r\nlogged";
          }
          $request->Finish;
        },
      );
      my @ends = map { (fastcgi_request($port, %request))[1] } 1 .. 2;
      waitpid $pid, 0;
      my @logs = grep { $_->{type} eq 'log' } sent->@*;

      is_deeply [
        map { [
          [map { $_->{body} } $logs[$_]{body}{items}->@*],
          $logs[$_]{time} >= $ends[$_]
          && ($_ == $#ends || $logs[$_]{time} < $ends[$_ + 1])
        ] } 0 .. $#logs
      ],
      [[['request 1'], !!1], [['request 2'], !!1]];
    };

  # Spec: telemetry/logs/#buffering. The worker hands over the logs of each
  # request as it ends; its sender process batches them, also while the
  # worker waits for the next request, and sends the rest when it ends.
  it 'sends the logs of its requests in batches from its sender process' =>
    sub {
      my $sentry = Sentry::Test::Server->start;
      my $listen = IO::Socket::INET->new(
        Listen    => 5,
        LocalAddr => '127.0.0.1',
        ReuseAddr => 1
      ) or die "listen: $!";
      my $port = $listen->sockport;
      close $listen;

      # Ends once the worker and its sender process are gone: Sentry must
      # outlive the sender, which would send again what got no response
      pipe my $stderr, my $worker_stderr or die "pipe: $!";
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        close $stderr;
        open STDERR, '>&', $worker_stderr or POSIX::_exit(1);
        Sentry::SDK->init({
          dsn                   => $sentry->dsn,
          batch_flush_interval  => 1,
          send_client_reports   => 0,
          auto_session_tracking => 0,
          shutdown_timeout      => 10,           # without END blocks, see below
        });
        my $request = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV,
          FCGI::OpenSocket("127.0.0.1:$port", 5));
        for my $number (1 .. 6) {
          $request->Accept >= 0 or last;
          Sentry::SDK->logger->info("request $number");
          print "Content-Type: text/plain\r\n\r\nlogged";
        }
        $request->Finish;
        POSIX::_exit(0);
      }

      close $worker_stderr;

      my @responses
      = map { (fastcgi_request($port, %request))[0] =~ /(logged)\z/ } 1 .. 5;
      $sentry->wait_until(sub { log_batches($sentry)->@* });
      my $while_waiting = log_batches($sentry);
      fastcgi_request($port, %request);
      waitpid $pid, 0;
      my $logged = '';
      while (IO::Select->new($stderr)->can_read(15)) {
        sysread($stderr, $logged, 4096, length $logged) or last;
      }

      is_deeply [\@responses, $while_waiting, log_batches($sentry), $logged],
      [
        [('logged') x 5],
        [[map {"request $_"} 1 .. 5]],
        [[map {"request $_"} 1 .. 5], ['request 6']], '',
      ];
    };

  # As systemd stops a service: SIGTERM to the whole process group, possibly
  # while the sender process still starts. Once the worker is gone, its
  # sender sends each log it batched once and ends.
  it 'sends the batched logs once when its process group gets SIGTERM' =>
    sub {
      my $sentry = Sentry::Test::Server->start;
      my $port   = do {
        my $listen = IO::Socket::INET->new(
          Listen    => 5,
          LocalAddr => '127.0.0.1',
          ReuseAddr => 1
        ) or die "listen: $!";
        $listen->sockport;
      };

      # Ends once the worker and its sender process are gone
      pipe my $stderr, my $worker_stderr or die "pipe: $!";
      pipe my $handed, my $worker_handed or die "pipe: $!";
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        close $_ for $stderr, $handed;
        $worker_handed->autoflush(1);
        open STDERR, '>&', $worker_stderr or POSIX::_exit(1);
        POSIX::setpgid(0, 0) or POSIX::_exit(1);
        Sentry::SDK->init({
          dsn                   => $sentry->dsn,
          batch_flush_interval  => 30,
          send_client_reports   => 0,
          auto_session_tracking => 0,
          shutdown_timeout      => 10,
        });
        my $request = FCGI::Request(\*STDIN, \*STDOUT, \*STDERR, \%ENV,
          FCGI::OpenSocket("127.0.0.1:$port", 5));
        my $number = 0;
        while ($request->Accept >= 0) {
          Sentry::SDK->logger->info('request ' . ++$number);
          print "Content-Type: text/plain\r\n\r\nlogged";
          $request->Finish;
          print {$worker_handed} '.';    # Finish handed its logs over
        }
        POSIX::_exit(0);
      }
      close $_ for $worker_stderr, $worker_handed;

      my @responses
      = map { (fastcgi_request($port, %request))[0] =~ /(logged)\z/ } 1 .. 5;
      my $handovers = '';
      while (length $handovers < 5 && IO::Select->new($handed)->can_read(10)) {
        sysread $handed, $handovers, 5, length $handovers or last;
      }
      kill TERM => -$pid;
      waitpid $pid, 0;
      my ($logged, $ended) = ('', !!0);
      while (IO::Select->new($stderr)->can_read(15)) {
        $ended = !sysread $stderr, $logged, 4096, length $logged and last;
      }

      is_deeply [\@responses, $handovers, log_batches($sentry), $ended,
        $logged],
      [[('logged') x 5], '.....', [[map {"request $_"} 1 .. 5]], !!1, ''];
    };

  # CGI::Application::Plugin::Sentry initializes the SDK in the first
  # request: its logs go to the sender process started then, which sends
  # them once the worker is gone
  it 'sends the logs of the request that initialized the SDK in it' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $port   = do {
      my $listen = IO::Socket::INET->new(
        Listen    => 5,
        LocalAddr => '127.0.0.1',
        ReuseAddr => 1
      ) or die "listen: $!";
      $listen->sockport;
    };
    my $code = <<~'PERL';
      package My::LoggingApp;
      use parent 'CGI::Application';
      use CGI::Application::Plugin::Sentry;
      use POSIX ();
      sub cgiapp_init {
        $_[0]->param(sentry_options => {
          dsn => $ARGV[0], auto_session_tracking => 0,
          send_client_reports => 0, batch_flush_interval => 30,
        });
      }
      sub setup { $_[0]->run_modes(start => 'logs') }
      sub logs { Sentry::SDK->logger->info('first request'); 'logged' }
      package main;
      require CGI::Fast;
      My::LoggingApp->new(QUERY => CGI::Fast->new)->run;
      $CGI::Fast::Ext_Request->Finish;
      POSIX::_exit(0);    # gone without END blocks: the sender sends
      PERL
    pipe my $stderr, my $worker_stderr or die "pipe: $!";
    my $pid = fork // die "fork: $!";
    if (!$pid) {
      close $stderr;
      open STDERR, '>&', $worker_stderr or POSIX::_exit(1);
      local $ENV{FCGI_SOCKET_PATH} = "127.0.0.1:$port";
      exec($^X, (map {"-I$_"} grep { !ref } @INC), q{-e}, $code, $sentry->dsn)
        or POSIX::_exit(1);
    }
    close $worker_stderr;
    my ($response) = fastcgi_request($port, %request);
    waitpid $pid, 0;
    my $logged = '';
    while (IO::Select->new($stderr)->can_read(15)) {
      sysread($stderr, $logged, 4096, length $logged) or last;
    }

    is_deeply [
      $response =~ /(logged)\z/,
      [map { $_->{body} } $sentry->logs->@*],
      $logged
      ],
      ['logged', ['first request'], ''];
  };

  # As in a service whose SENTRY_* variables are set for the process
  # (systemd, docker): the web server passes none of them with the request,
  # and the plugin initializes the SDK only in the first request, when FCGI
  # has replaced %ENV with the request's parameters
  it 'reads SENTRY_* variables from the process, not from the request' =>
    sub {
      my $port = do {
        my $listen = IO::Socket::INET->new(
          Listen    => 5,
          LocalAddr => '127.0.0.1',
          ReuseAddr => 1
        ) or die "listen: $!";
        $listen->sockport;
      };
      my $code = <<~'PERL';
        package My::EnvApp;
        use parent 'CGI::Application';
        use CGI::Application::Plugin::Sentry;
        use POSIX ();
        # Its session would go to the DSN from the sender process at once
        sub cgiapp_init {
          $_[0]->param(sentry_options => { auto_session_tracking => 0 });
        }
        sub setup { $_[0]->run_modes(start => 'options') }
        sub options {
          my $options = Sentry::SDK->get_client->get_options;
          return join ',', map { $options->{$_} // 'none' }
            qw(dsn release environment);
        }
        package main;
        require CGI::Fast;
        My::EnvApp->new(QUERY => CGI::Fast->new)->run;
        $CGI::Fast::Ext_Request->Finish;
        POSIX::_exit(0);    # no client reports to the DSN at exit
        PERL
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        local %ENV = (
          %ENV,
          FCGI_SOCKET_PATH   => "127.0.0.1:$port",
          SENTRY_DSN         => 'http://key@127.0.0.1:9/1',
          SENTRY_RELEASE     => 'from-process',
          SENTRY_ENVIRONMENT => 'staging',
        );
        exec($^X, (map {"-I$_"} grep { !ref } @INC), q{-e}, $code)
        or die "exec: $!";
      }
      my ($response) = fastcgi_request($port, %request);
      waitpid $pid, 0;

      is_deeply [$response =~ /\r?\n\r?\n(.*)\z/s],
      ['http://key@127.0.0.1:9/1,from-process,staging'];
    };
};

runtests;
