use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/lib/fake-mod_perl";
use Local::Event qw(thrown_exception);
use Local::Spec;

use Apache2::MPM;
use Apache2::PerlSections;
use Apache2::RequestRec;
use Apache2::RequestUtil;
use Apache2::ServerRec;
use Apache2::ServerUtil;
use APR::Table;
use CGI;
use Errno          ();
use Local::Capture qw(capture stderr_of);
use Local::Mock    qw(stub wrap);
use Local::ModPerl qw(serve);
use Sentry::Internal::Runtime;
use Sentry::SDK;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Queue;

# Against fakes of mod_perl's API (see t/lib/fake-mod_perl/README); the
# real thing is tested by xt/mod_perl

my $transport;
my @process_scopes
  = (Sentry::SDK->get_isolation_scope, Sentry::SDK->get_current_scope);

sub in_process_scopes () {
  return Sentry::SDK->get_isolation_scope == $process_scopes[0]
    && Sentry::SDK->get_current_scope == $process_scopes[1];
}

sub request (%args) {
  my $headers = delete $args{headers} // [];
  return Apache2::RequestRec->new(
    headers_in => APR::Table->new(pairs => $headers),
    %args
  );
}

# The events and root spans (of requests, with plain attribute values, as
# type root_span) sent, in the order they were sent
sub payloads_sent ($transport) {
  return [
    map {
          $_->type eq 'event' ? $_->payload
        : $_->type eq 'span' ? map { root_span($_) }
        grep { $_->{is_segment} }
        $_->payload->{items}->@*
        : ()
    } map { $_->items->@* } $transport->envelopes->@*
  ];
}

sub root_span ($span) {
  my $attributes = $span->{attributes};
  return {
    $span->%*,
    type       => 'root_span',
    attributes =>
      { map { ($_ => $attributes->{$_}{value}) } keys $attributes->%* },
  };
}

sub summaries () {
  return [
    map {
      my $span       = $_->{type};
      my $attributes = $_->{attributes} // {};
      +{
        type      => $_->{type} // 'event',
        name      => $span ? $_->{name} : $_->{transaction},
        source    => $attributes->{'sentry.segment.name.source'},
        status    => $_->{status},
        message   => $_->{message} // thrown_exception($_)->{value},
        mechanism => thrown_exception($_)->{mechanism}{type},
        user      => $span
        ? (
          defined $attributes->{'user.id'}
          ? { id => $attributes->{'user.id'} }
          : undef)
        : $_->{user},
      }
    } payloads_sent($transport)->@*
  ];
}

{

  package My::App;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes([qw(hello)]);
  }

  sub hello ($self) {'hello'}

  # Groups its requests by page
  package My::App::Renaming;
  use Sentry::Internal::Base 'My::App';

  sub hello ($self) {
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_transaction_name('GET My::Page');
    });
    Sentry::SDK->capture_message('hello');
    return 'hello';
  }

  package My::App::DyingSetup;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) { die "no setup\n" }

  package My::App::DyingModeParam;
  use Sentry::Internal::Base 'My::App';

  sub setup ($self) {
    $self->SUPER::setup;
    $self->mode_param(sub { die "no run mode\n" });
  }
}

describe 'Sentry::Integration::ModPerl' => sub {
  before all => sub {
    $ENV{MOD_PERL}             = 'mod_perl/2.0.12';
    $ENV{MOD_PERL_API_VERSION} = 2;
  };

  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
  };

  # Also the parent process of the workers, which serves no request: its
  # release health is that of the requests
  it 'tells that the process runs a web application' => sub {
    ok(Sentry::Internal::Runtime->is_web_application);
  };

  it 'gives every request a root span and its scopes' => sub {
    my @in_request;
    serve(
      request(
        unparsed_uri => '/perl/hello.pl?page=2&token=abc',
        headers      => [[Host => 'example.com'], [Cookie => 'a=b']],
      ),
      sub ($r) {
        push @in_request, in_process_scopes;
        Sentry::SDK->set_user({ id => 'jane' });
        Sentry::SDK->capture_message('hello');
      }
    );

    is_deeply [
      \@in_request, in_process_scopes,
      summaries,    payloads_sent($transport)->[0]{request}
      ],
      [
        [!!0],
        !!1,
        [
          {
            type      => 'event',
            name      => 'GET /perl/hello.pl',
            source    => undef,
            status    => undef,
            message   => 'hello',
            mechanism => undef,
            user      => { id => 'jane' },
          },
          {
            type      => 'root_span',
            name      => 'GET /perl/hello.pl',
            source    => 'url',
            status    => 'ok',
            message   => undef,
            mechanism => undef,
            user      => { id => 'jane' },
          },
        ],
        {
          url          => 'http://example.com/perl/hello.pl',
          method       => 'GET',
          query_string => { page => 2,             token  => '[Filtered]' },
          headers      => { Host => 'example.com', Cookie => '[Filtered]' },
          env          => { SERVER_NAME => 'example.com', SERVER_PORT => 80 },
        },
      ];
  };

  # Without sender process nothing would send them while the worker waits
  # for its next request
  it 'sends the logs of each request as it ends' => sub {
    my @sent_by_then;
    for my $number (1, 2) {
      serve(request(unparsed_uri => '/perl/hello.pl'),
        sub ($r) { Sentry::SDK->logger->info("request $number") });
      push @sent_by_then, [map { $_->{body} } $transport->logs->@*];
    }

    is_deeply \@sent_by_then, [['request 1'], ['request 1', 'request 2']];
  };

  # httpd and the cleanups after the SDK's see what the cleanups before
  # left, not what sending left
  it 'leaves $! and $? alone when it sends as the request ends' => sub {
    wrap(
      'Sentry::Transport::Memory',
      'send_envelope',
      sub ($send, @args) {
        $send->(@args);
        ($!, $?) = (Errno::EAGAIN(), 512);
      }
    );
    serve(
      request(),
      sub ($r) {
        Sentry::SDK->logger->info('sent as the request ends');
        $r->pool->cleanup_register(
          sub ($) { ($!, $?) = (Errno::ENOENT(), 256) });
      }
    );
    my @after = (0+ $!, $?);

    is_deeply [\@after, [map { $_->{body} } $transport->logs->@*]],
      [[Errno::ENOENT(), 256], ['sent as the request ends']];
  };

  it 'gives traces_sampler the request' => sub {
    my @requests;
    Sentry::SDK->init({
      transport      => $transport,
      traces_sampler => sub ($context) {
        push @requests,
          { map { ($_ => $context->{$_}) }
            grep {/\A(?:url|http\.request)\./} keys $context->%* };
        return 0;
      },
    });
    serve(
      request(
        unparsed_uri => '/users?page=2',
        headers      => [[Host => 'example.com'], ['X-Probe' => 'health']],
      ),
      sub ($r) { }
    );

    is_deeply \@requests,
      [{
        'url.full'                    => 'http://example.com/users',
        'url.path'                    => '/users',
        'url.scheme'                  => 'http',
        'url.query'                   => 'page=2',
        'http.request.method'         => 'GET',
        'http.request.header.host'    => ['example.com'],
        'http.request.header.x-probe' => ['health'],
      }];
  };

  it 'names headers alike, whatever case the client sent' => sub {
    serve(
      request(
        headers => [
          [host         => 'example.com'],
          ['user-agent' => 'test'],
          ['X-CUSTOM'   => 'a'],
          ['x-custom'   => 'b'],
        ]
      ),
      sub ($r) { Sentry::SDK->capture_message('lowercase') }
    );

    is_deeply payloads_sent($transport)->[0]{request}{headers},
      {
        Host         => 'example.com',
        'User-Agent' => 'test',
        'X-Custom'   => [qw(a b)]
      };
  };

  it 'gives errors of requests without cookies the request data' => sub {
    serve(request(), sub ($r) { Sentry::SDK->capture_message('no cookies') });

    is_deeply payloads_sent($transport)->[0]{request}{url},
      'http://example.com/';
  };

  it 'keeps the data of requests apart' => sub {
    serve(request(), sub ($r) { Sentry::SDK->set_user({ id => 'jane' }) });
    serve(request(), sub ($r) { Sentry::SDK->capture_message('second') });

    is_deeply [map { $_->{user} } summaries->@*],
      [{ id => 'jane' }, undef, undef];
  };

  it 'sends after the response' => sub {
    my $held_in_handler;
    serve(
      request(),
      sub ($r) {
        $held_in_handler = Sentry::Internal::Transport::Queue->is_held;
      }
    );

    is_deeply [$held_in_handler, Sentry::Internal::Transport::Queue->is_held],
      [!!1, !!0];
  };

  it 'captures the error a handler died with' => sub {
    serve(request(unparsed_uri => '/dies'), sub ($r) { die "oops\n" });

    is_deeply [map { [$_->@{qw(type message mechanism status)}] }
        summaries->@*],
      [
        ['event',     'oops', 'auto.http.mod_perl', undef],
        ['root_span', undef,  undef,                'error'],
      ];
  };

  # It catches the script's error and notes it
  it 'cleans up the error ModPerl::Registry leaves' => sub {
    serve(
      request(),
      sub ($r) {
        eval { die "script failed\n" };
        $r->status(500);
        $r->notes->set('error-notes' => "$@,");
      }
    );

    is_deeply [map { $_->{message} } summaries->@*], ['script failed', undef];
  };

  it 'leaves the errors of other modules to them' => sub {
    serve(
      request(handler => 'proxy-server'),
      sub ($r) {
        $r->status(502);
        $r->notes->set('error-notes' => 'Error reading from remote server');
      }
    );

    is_deeply [map { [$_->@{qw(type message status)}] } summaries->@*],
      [['root_span', undef, 'error']];
  };

  it 'captures what a handler of another module died with' => sub {
    serve(
      request(handler => 'proxy-server'),
      sub ($r) { die "access check failed\n" }
    );

    is_deeply [map { [$_->@{qw(type message)}] } summaries->@*],
      [['event', 'access check failed'], ['root_span', undef]];
  };

  it 'leaves an error the application captured alone' => sub {
    serve(
      request(),
      sub ($r) {
        eval { die "oops\n" };
        Sentry::SDK->capture_exception($@);
        die $@;
      }
    );

    is_deeply [map { [$_->@{qw(type message)}] } summaries->@*],
      [['event', 'oops'], ['root_span', undef]];
  };

  it 'names requests of methods it does not know _OTHER' => sub {
    serve(request(method => 'FOO'), sub ($r) { });

    is summaries->[0]{name}, '_OTHER /';
  };

  it 'ends requests the client aborted with their HTTP status' => sub {
    my $r = request();
    $r->connection->aborted(1);
    $r->status(500);
    serve($r, sub ($r) { });

    is summaries->[0]{status}, 'error';
  };

  # Apache's parent waking its children
  it 'leaves out the internal dummy connections of Apache' => sub {
    serve(
      request(
        method       => 'OPTIONS',
        unparsed_uri => '*',
        headers      => [[
          'User-Agent' =>
            'Apache/2.4.71 (Debian) mod_perl/2.0.12 (internal dummy connection)'
        ]]
      ),
      sub ($r) { }
    );

    is_deeply [scalar payloads_sent($transport)->@*, in_process_scopes],
      [0, 1];
  };

  it 'leaves subrequests and internal redirects to the initial request' =>
    sub {
      serve(request(is_initial_req => 0), sub ($r) { });

      is_deeply [scalar payloads_sent($transport)->@*, in_process_scopes],
      [0, 1];
    };

  it 'lets CGI::Application adopt the request' => sub {
    serve(
      request(
        unparsed_uri => '/cgi-bin/app.pl?page=2',
        headers      => [[Host => 'example.com'], ['User-Agent' => 'test']],
      ),
      sub ($r) {

        # As mod_perl sets it for the response phase only
        local %ENV
          = (%ENV, CGI_APP_RETURN_ONLY => 1, REQUEST_METHOD => 'GET');
        CGI::initialize_globals();
        capture { My::App->new->run };
      }
    );

    is_deeply [
      map {
        my $attributes = $_->{attributes};
        [
          $_->@{qw(type name)},
          {
            map  { ($_ => $attributes->{$_}) }
            grep {/\A(?:url|http\.request)\./} keys $attributes->%*
          }
        ]
      } payloads_sent($transport)->@*
      ],
      [[
        'root_span',
        'GET My::App#hello',
        {
          'url.full'                 => 'http://example.com/cgi-bin/app.pl',
          'url.path'                 => '/cgi-bin/app.pl',
          'url.scheme'               => 'http',
          'http.request.method'      => 'GET',
          'url.query'                => 'page=2',
          'http.request.header.host' => ['example.com'],
          'http.request.header.user-agent' => ['test'],
        }
      ]];
  };

  it 'keeps the name a CGI::Application gave the request' => sub {
    serve(
      request(unparsed_uri => '/cgi-bin/app.pl'),
      sub ($r) {
        local %ENV
          = (%ENV, CGI_APP_RETURN_ONLY => 1, REQUEST_METHOD => 'GET');
        CGI::initialize_globals();
        capture { My::App::Renaming->new->run };
      }
    );

    is_deeply [map { [$_->@{qw(type name source message)}] } summaries->@*],
      [
        ['event',     'GET My::Page', undef,    'hello'],
        ['root_span', 'GET My::Page', 'custom', undef],
      ];
  };

  for my $class (qw(My::App::DyingSetup My::App::DyingModeParam)) {
    it "captures the error of $class once" => sub {
      local %ENV = (%ENV, CGI_APP_RETURN_ONLY => 1, REQUEST_METHOD => 'GET');
      serve(
        request(unparsed_uri => '/cgi-bin/app.pl'),
        sub ($r) {
          CGI::initialize_globals();
          capture { $class->new->run };
        }
      );

      is_deeply [map { [$_->@{qw(type mechanism status)}] } summaries->@*],
        [
          ['event',     'auto.http.cgi_application', undef],
          ['root_span', undef,                       'error'],
        ];
    };
  }

  it 'leaves the scopes of the process alone if it cannot clean up' => sub {
    stub('APR::Pool', 'cleanup_register', sub (@) { die "no cleanup\n" });
    capture {
      serve(request(), sub ($r) { })
    };

    is in_process_scopes, 1;
  };

  it 'gives errors the body CGI::Application read' => sub {
    local %ENV = (%ENV, CGI_APP_RETURN_ONLY => 1);
    serve(
      request(method => 'POST', unparsed_uri => '/cgi-bin/app.pl'),
      sub ($r) {
        local $ENV{REQUEST_METHOD} = 'POST';
        local $ENV{CONTENT_TYPE}   = 'application/x-www-form-urlencoded';
        my $query = CGI->new({ name => 'jane' });
        capture { My::App->new(QUERY => $query)->run };
        Sentry::SDK->capture_message('after the application');
      }
    );

    my ($event) = grep { !$_->{type} } payloads_sent($transport)->@*;
    is_deeply $event->{request}{data}, { name => 'jane' };
  };

  it 'reads status and error of the last request of internal redirects' =>
    sub {
      my $r = request(unparsed_uri => '/redirects');
      serve(
        $r,
        sub ($r) {
          my $redirect = request(unparsed_uri => '/dies', is_initial_req => 0);
          $redirect->status(500);
          $redirect->notes->set('error-notes' => "redirect target died\n");
          $r->next($redirect);
        }
      );

      is_deeply [map { [$_->@{qw(type name message status)}] } summaries->@*],
      [
        ['event',     'GET /redirects', 'redirect target died', undef],
        ['root_span', 'GET /redirects', undef,                  'error'],
      ];
    };

  # E.g. a ModPerl::Registry script initializing the SDK: the request's
  # post-read phase is over
  it 'starts the request the SDK is initialized in' => sub {
    my $handlers = Apache2::ServerUtil->server->handlers;
    {
      local $handlers->{PerlPostReadRequestHandler} = [];
      serve(
        request(),
        sub ($r) {
          local $Apache2::RequestUtil::Request = $r;
          Sentry::Integration::ModPerl->new->setup_once;
          Sentry::SDK->set_user({ id => 'jane' });
          Sentry::SDK->capture_message('initialized');
        }
      );
    }
    serve(request(), sub ($r) { Sentry::SDK->capture_message('next') });

    is_deeply [in_process_scopes,
      map { [$_->@{qw(type message user)}] } summaries->@*],
      [
        1,
        ['event',     'initialized', { id => 'jane' }],
        ['root_span', undef,         { id => 'jane' }],
        ['event',     'next',        undef],
        ['root_span', undef,         undef],
      ];
  };

  it 'starts a request once, also if registered twice' => sub {
    my $r = request();
    serve($r, sub ($r) { Sentry::Integration::ModPerl::handler($r) });

    is scalar payloads_sent($transport)->@*, 1;
  };

  describe 'registering' => sub {

    # The main server, a virtual host sharing its interpreter, one with an
    # interpreter of its own
    sub servers () {
      my $parent
        = Apache2::ServerRec->new(is_virtual => 1, options => { Parent => 1 });
      my $plain = Apache2::ServerRec->new(is_virtual => 1, next => $parent);
      return (Apache2::ServerRec->new(next => $plain), $plain, $parent);
    }

    # The number of PostReadRequest handlers per server after setting up
    sub registered (@servers) {
      stub('Apache2::ServerUtil', 'server', sub ($class) { $servers[0] });
      Sentry::Integration::ModPerl->new->setup_once;
      return [
        map { scalar(($_->handlers->{PerlPostReadRequestHandler} // [])->@*) }
          @servers
      ];
    }

    it 'serves the main server and its virtual hosts' => sub {
      my ($main, $plain) = servers();
      $plain->next(undef);

      is_deeply registered($main, $plain), [1, 1];
    };

    it 'leaves servers of other interpreters alone, and says so' => sub {
      my $registered;
      my $stderr = stderr_of { $registered = registered(servers()) };

      is_deeply [$registered, $stderr =~ /(PerlPostReadRequestHandler)/],
        [[0, 0, 0], 'PerlPostReadRequestHandler'];
    };

    it 'stays quiet if a server names its handler' => sub {
      my @servers = servers();
      $servers[2]->push_handlers(
        PerlPostReadRequestHandler => 'Sentry::Integration::ModPerl');

      is stderr_of { registered(@servers) }, '';
    };

    it 'serves the host of the <Perl> section it is set up in' => sub {
      my @servers = servers();
      local $Apache2::PerlSections::Server = $servers[2];

      is_deeply registered(@servers), [0, 0, 1];
    };

    it 'warns that threaded MPMs are not supported' => sub {
      local $Apache2::MPM::Threaded = 1;
      my ($main) = servers();
      $main->next(undef);
      my $stderr = stderr_of { registered($main) };

      like $stderr, qr/supports only the prefork MPM/;
    };
  };

  it 'does nothing without a client, and says why once' => sub {
    my $quiet  = stderr_of { Sentry::SDK->init({ dsn => '' }) };
    my $stderr = stderr_of { Sentry::SDK->init({}) for 1 .. 2 };
    my $in_request;
    serve(request(), sub ($r) { $in_request = in_process_scopes });

    is_deeply [$in_request, $quiet, [$stderr =~ /(PerlPassEnv SENTRY_DSN)/g]],
      [1, '', ['PerlPassEnv SENTRY_DSN']];
  };
};

runtests;
