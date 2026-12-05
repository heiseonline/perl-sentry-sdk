use FindBin ();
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
use IO::Socket::INET;
use Local::HttpServer;
use Local::Mock qw(stub);
use Local::Wait qw(wait_until);
use Mock::Sentry::Sender;
use POSIX        ();
use Scalar::Util qw(weaken);
use Sentry::JSON qw(decode_json encode_json);
use Sentry::DSN;
use Sentry::SDK;
use Sentry::Transport::Http;
use Time::HiRes qw(time);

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
  use Sentry::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes([qw(hello renamed quiet own_header)]);
  }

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

  my $sender = Mock::Sentry::Sender->new;
  my $send   = \&Mock::Sentry::Sender::send;
  no warnings 'redefine';
  *Mock::Sentry::Sender::send = sub ($self, @requests) {
    my @result = $self->$send(@requests);
    open my $fh, '>>', "$dir/sent" or die $!;
    for my $sent (@{ $self->requests }[-@requests .. -1]) {
      print {$fh} encode_json({
        time => time,
        type => $sent->{envelope}{items}[0]{header}{type},
        body => $sent->{body},
        }),
        "\n";
    }
    close $fh;
    return @result;
  };
  my %sdk_options = (
    traces_sample_rate => 1,
    transport          => Sentry::Transport::Http->new(
      dsn               => Sentry::DSN->parse('https://key@example.com/1'),
      _sender           => $sender,
      _loop_sender      => $sender,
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

sub summaries () {
  return [
    map { {
      type   => $_->{type},
      name   => $_->{body}{transaction},
      source => $_->{body}{transaction_info}{source},
      status => $_->{body}{contexts}{trace}{status},
      user   => $_->{body}{user},
      url    => $_->{body}{request}{url},
    } } sent->@*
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
      use Sentry::Runtime;
      use Sentry::SDK;
      use Sentry::Transport::Memory;
      my $before = Sentry::Runtime->is_web_application;
      Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
      print $before ? 1 : 0, Sentry::Runtime->is_web_application ? 1 : 0;
      PERL
    open my $child, '-|', $^X, (map {"-I$_"} grep { !ref } @INC), '-e', $code
      or die "Cannot run perl: $!";
    my $output = do { local $/ = undef; readline $child };
    close $child;

    is_deeply [$output, $?], ['01', 0];
  };

  it 'gives each request of an FCGI loop a transaction, sent after it' =>
    sub {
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
            type   => 'transaction',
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
            type   => 'transaction',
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

    is_deeply [map { $_->{status} } summaries->@*],
      ['not_found', 'unavailable', 'permission_denied', undef];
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
        stub('Sentry::Web::Request', 'begin',
          sub (@) { die "begin failed\n" });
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
      [['transaction', 'GET /app.fcgi']];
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
      [['transaction', '_OTHER /app.fcgi']];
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
      ['ok', ['transaction', 'GET /app.fcgi']];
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
        ['event',       { id => 'jane' }],
        ['transaction', { id => 'jane' }],
        ['event',       undef],
        ['transaction', undef],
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
        ['event',       { id => 'jane' }, undef],
        ['event',       undef,            'http://example.com/app.fcgi'],
        ['transaction', undef,            'http://example.com/app.fcgi'],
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
        ['event',       { id => 'jane' }, undef],
        ['event',       undef,            'http://example.com/app.fcgi'],
        ['transaction', undef,            'http://example.com/app.fcgi'],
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
      [['transaction', 'GET /app.fcgi']];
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
      [['transaction', 'GET /app.fcgi']];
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
        ['event', 'GET My::App#hello', undef, undef, { id => 'jane' }],
        [
          'transaction', 'GET My::App#hello',
          'component',   'ok',
          { id => 'jane' }
        ],
      ];
  };
  it 'keeps the name a CGI::Application in a CGI::Fast loop gave' => sub {
    my ($pid, $port) = start_worker(1, \&serve_cgi_fast);
    fastcgi_request($port, %request, QUERY_STRING => 'rm=renamed');
    waitpid $pid, 0;

    is_deeply [map { [$_->@{qw(type name source)}] } summaries->@*],
      [
        ['event',       'GET My::Page', undef],
        ['transaction', 'GET My::Page', 'custom'],
      ];
  };

  # As applications do: `weaken $c` in cgiapp_init, so that the callbacks
  # do not keep the object alive. Its callbacks see the transaction while it
  # lives, as the loop's next Accept, which ends the request, comes after.
  it 'ends the transaction of a CGI::Application while it lives' => sub {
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

    is_deeply [map { [$_->{type}, $_->{body}{tags}] } sent->@*],
      [
        [
          'event',
          {
            user           => 'jane',
            hint           => 'My::App',
            runmode        => 'hello',
            'cgiapp.class' => 'My::App',
          }
        ],
        [
          'transaction',
          {
            user               => 'jane',
            hint               => 'My::App',
            runmode            => 'hello',
            'cgiapp.class'     => 'My::App',
            'http.status_code' => '200',
          }
        ],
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
      ['missing', ['transaction', 'GET My::App#own_header', 'not_found']];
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
    is_deeply [map { [$_->{type}, $_->{body}{request}] } sent->@*],
      [
        ['transaction', \%quiet],
        [
          'event',
          {
            %hello, env => { SERVER_NAME => 'example.com', SERVER_PORT => 80 }
          }
        ],
        ['transaction', \%hello],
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
        ['event',       'GET My::App#hello', undef, { id => 'jane' }],
        ['transaction', 'GET My::App#hello', 'ok',  { id => 'jane' }],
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
        sub cgiapp_init { $_[0]->param(sentry_options => {}) }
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
