use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception throw_frame);
use Local::Spec;

use CGI;
use Local::Capture qw(capture);
use Local::Match qw(is_matching timestamp);
use Local::Mock qw(spy stub stub_env);
use Mock::Sentry::Delivery;
use Mock::Sentry::Transport::HTTP;
use File::Temp ();
use POSIX ();
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::JSON qw(json_false);
use Scalar::Util qw(refaddr weaken);
use Sentry::Client;
use Sentry::Internal::AtExit ();
use Sentry::DSN;
use Fixture::CGIApplicationPlugin ();
use Sentry::SDK;
use Sentry::Transport::Http;
use Sys::Hostname 'hostname';

$CGI::USE_PARAM_SEMICOLONS = 0;

my @hints;
my @hinted_apps;
my $transport;

# The events and root spans sent, in this order; root spans (type root)
# with their attributes as plain values
sub events() {
  Sentry::Internal::Client::Cores->current->send_buffered('span');
  return [
    map {
      $_->type eq 'event'
        ? $_->payload
        : $_->type eq 'span'
          ? map { _root($_) } grep { $_->{is_segment} } $_->payload->{items}->@*
          : ()
    }
      map { $_->items->@* }
      $transport->envelopes->@*,
  ];
}

sub _root($span) {
  my $attributes = $span->{attributes};
  return {
    $span->%*,
    type => 'root',
    attributes => {
      map { ($_ => $attributes->{$_}{value}) } keys $attributes->%*,
    },
  };
}

sub _is_root($sent) {
  return ($sent->{type} // '') eq 'root';
}

# The status of a root span, the HTTP status it ended with
sub status($sent) {
  return _is_root($sent) ? $sent->{status} : undef;
}

sub http_status($sent) {
  return _is_root($sent)
    ? $sent->{attributes}{'http.response.status_code'}
    : $sent->{tags}{'http.status_code'};
}

# The isolation and the current scope of the process, outside of requests
my @process_scopes = (
  Sentry::SDK->get_isolation_scope,
  Sentry::SDK->get_current_scope,
);

sub in_process_scopes() {
  return (
    Sentry::SDK->get_isolation_scope == $process_scopes[0] &&
    Sentry::SDK->get_current_scope == $process_scopes[1]
  );
}

{
  package My::Application;
  use Sentry::Internal::Base 'CGI::Application';

  use CGI::Application::Plugin::Sentry;

  our %OPTIONS = (
    dsn => 'https://ff21cbe6ddaf4314833eabd2075e38e3@example.com/foo/bar/2',
    traces_sample_rate => 1,
    before_send => sub ($event, $hint) {
      push @hints, $hint;
      push @hinted_apps, [
        ref $hint->{cgiapp},
        Scalar::Util::isweak($hint->{cgiapp}),
      ];
      return $event;
    },
  );

  # Called at the end of every request, if set
  our $On_teardown;

  sub cgiapp_init($self) {
    $self->param(sentry_options => { %OPTIONS });
  }

  sub teardown($self) {
    $On_teardown->() if $On_teardown;
    return;
  }

  sub cgiapp_prerun($self, $rm) {
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_tags({ bla => 'blubb' });
    });
  }

  sub setup($self) {
    $self->start_mode('mode1');
    $self->run_modes([qw(
      mode1 remembers last_event not_found redirect_away prints_headers
    )]);
    $self->run_modes(dies => \&Fixture::CGIApplicationPlugin::dies);
  }

  sub mode1($self) {
    Sentry::SDK->capture_message('hello');
    return 'abc';
  }

  # Sets data of all kinds; requests must not inherit it
  sub remembers($self) {
    Sentry::SDK->set_user({ id => 'remembered' });
    Sentry::SDK->set_tag(remembered => 1);
    Sentry::SDK->add_breadcrumb({ message => 'remembered' });
    Sentry::SDK->capture_message('remembers');
    return '';
  }

  sub last_event($self) {
    return Sentry::SDK->last_event_id // 'none';
  }

  sub not_found($self) {
    $self->header_props(-status => '404 Not Found');
    return 'nope';
  }

  sub redirect_away($self) {
    $self->header_type('redirect');
    $self->header_props(-url => 'https://example.com/');
    return '';
  }

  sub prints_headers($self) {
    $self->header_type('none');
    return "Status: 204\r\n\r\n";
  }
}

{
  package My::ApplicationWithErrorMode;
  use Sentry::Internal::Base 'My::Application';

  sub setup($self) {
    $self->SUPER::setup;
    $self->error_mode('error_page');
  }

  sub error_page($self, $error) {
    $self->header_props(-status => 500);
    return "error: $error";
  }
}

{
  # Turns exceptions into error pages: exceptions may be answers
  package My::ApplicationWithNotFoundErrors;
  use Sentry::Internal::Base 'My::Application';

  sub setup($self) {
    $self->SUPER::setup;
    $self->error_mode('error_page');
  }

  sub error_page($self, $error) {
    $self->header_props(-status => '404 Not Found') if $error =~ /oops/;
    return "error: $error";
  }
}

{
  package My::ApplicationDyingInPrerun;
  use Sentry::Internal::Base 'My::Application';

  sub cgiapp_prerun($self, $rm) {
    Fixture::CGIApplicationPlugin::fails_in_prerun($self, $rm);
  }
}

{
  # A callback running a hook of its own: call_hook in call_hook
  package My::ApplicationDyingInNestedHook;
  use Sentry::Internal::Base 'My::Application';

  __PACKAGE__->new_hook('nested');
  __PACKAGE__->add_callback(nested => sub ($self) { die "nested failed\n" });

  sub cgiapp_prerun($self, $rm) {
    $self->call_hook('nested');
  }
}

{
  # Throws without the die handler, which records the stack of throws
  package My::ApplicationDyingInPrerunUnseen;
  use Sentry::Internal::Base 'My::Application';

  sub cgiapp_prerun($self, $rm) {
    local $SIG{__DIE__};
    die "unseen prerun failure\n";
  }
}

{
  package My::ApplicationDyingInPrerunWithObject;
  use Sentry::Internal::Base 'My::Application';

  sub cgiapp_prerun($self, $rm) {
    Fixture::CGIApplicationPlugin::fails_in_prerun_with_object($self, $rm);
  }
}

{
  package My::ApplicationDyingInNestedHookWithObject;
  use Sentry::Internal::Base 'My::Application';

  __PACKAGE__->new_hook('nested');
  __PACKAGE__->add_callback(
    nested => \&Fixture::CGIApplicationPlugin::fails_with_object,
  );

  sub cgiapp_prerun($self, $rm) {
    $self->call_hook('nested');
  }
}

{
  # Catches the message of call_hook, makes another application and
  # reports the message
  package My::ApplicationReportingHookFailureLater;
  use Sentry::Internal::Base 'My::Application';

  __PACKAGE__->new_hook('failing');
  __PACKAGE__->add_callback(failing => sub ($self) {
    die Fixture::CGIApplicationPlugin::PrerunError->new;
  });

  sub mode1($self) {
    eval { $self->call_hook('failing') };
    my $error = $@;
    My::Application->new;
    Sentry::SDK->capture_exception($error);
    return 'reported';
  }
}

{
  # Ends the process in teardown, as some CGI scripts do
  package My::ApplicationExiting;
  use Sentry::Internal::Base 'My::Application';

  sub teardown($self) {
    exit 0;
  }
}

{
  # Embeds an application with the plugin, without options of its own
  package My::EmbeddingApplication;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup($self) {
    $self->start_mode('page');
    $self->run_modes([qw(page)]);
  }

  sub page($self) {
    My::Application->new->run;
    return 'page';
  }
}

{
  # Serves several requests with one object, as FastCGI loops may do
  package My::ApplicationReused;
  use Sentry::Internal::Base 'My::Application';

  sub cgiapp_prerun($self, $rm) {
    die "prerun failed\n" if $self->query->param('die_in_prerun');
    return $self->SUPER::cgiapp_prerun($rm);
  }
}

{
  package My::ApplicationWithClosure;
  use Sentry::Internal::Base 'My::Application';

  our $OPTIONS;
  our @SENT_BY;
  my $requests = 0;

  # A new closure per request, as in typical applications
  sub cgiapp_init($self) {
    my $request = ++$requests;
    $OPTIONS = {
      %My::Application::OPTIONS,
      before_send => sub ($event, $hint) {
        push @SENT_BY, $request;
        return $event;
      },
    };
    $self->param(sentry_options => $OPTIONS);
  }
}

{
  package My::ApplicationWithoutOptions;
  use Sentry::Internal::Base 'My::Application';

  sub cgiapp_init($self) {}
}

{
  package My::ApplicationWithoutDsn;
  use Sentry::Internal::Base 'My::Application';

  sub cgiapp_init($self) {
    $self->param(sentry_options => {});
  }
}

sub post_request(%env) {
  run_app('My::Application', REQUEST_METHOD => 'POST', %env);
  return events()->[0]{request};
}

# Returns the output; the application object is gone afterwards
# What the sent events are about
sub summaries() {
  return [
    map {
      {
        type => $_->{type} // 'event',
        message => $_->{message} // thrown_exception($_)->{value},
        transaction => _is_root($_) ? $_->{name} : $_->{transaction},
        status => status($_),
        user => _is_root($_) ? $_->{attributes}{'user.id'} : $_->{user},
      }
    } events->@*,
  ];
}

# Runs a new object of the class, or the given object with a new query
sub run_app($class, %env) {
  my ($result, $err) = run_app_with_stderr($class, %env);
  die $err if $err;
  return $result;
}

# The output and what went to STDERR
sub run_app_with_stderr($class, %env) {
  my $body = delete $env{body} // '';
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST => 'example.com',
    REQUEST_METHOD => 'GET',
    CONTENT_LENGTH => length $body,
    %env,
  );
  delete local $ENV{SENTRY_DSN};
  open my $stdin, '<', \$body or die $!;
  local *STDIN = $stdin;

  # CGI reuses the parameters of the previous request otherwise
  CGI::initialize_globals();

  my $app = ref $class ? $class->query(CGI->new) && $class : $class->new;
  my ($out, $err, $result) = capture { $app->run };
  return ($result, $err);
}

describe 'CGI::Application::Plugin::Sentry' => sub {
  my $case = 0;

  before each => sub {
    $transport = Mock::Sentry::Transport::HTTP->new;
    @hints = ();
    @hinted_apps = ();

    # A client of its own per case (the plugin initializes again when a
    # SENTRY_* variable changes): what a client sends in batches, such as
    # spans, goes to the transport it was created with
    stub('Sentry::Internal::Client::Core', 'transport', sub { $transport });
    stub_env(SENTRY_DIST => 'case ' . ++$case);
  };

  describe 'GET mode1' => sub {
    my $out;

    before each => sub {
      $out = run_app(
        'My::Application',
        HTTPS => 'ON',
        QUERY_STRING => 'a=b&d=e',
        REQUEST_URI => '/abc/def',
      );
    };

    it 'returns the unaltered http response' => sub {
      is $out, "Content-Type: text/html; charset=ISO-8859-1\r\n\r\nabc";
    };

    it 'sends the message and the root span' => sub {
      is_deeply [map { $_->{type} // $_->{message} } events->@*],
        ['hello', 'root'];
    };

    it 'provides request details' => sub {
      is_deeply events->[0]{request}, {
        url => 'https://example.com/abc/def',
        method => 'GET',
        query_string => { a => 'b', d => 'e' },
        headers => { Host => 'example.com', 'Content-Length' => 0 },
      };
    };

    it 'sets tags in the request scope only' => sub {
      is_deeply
        [
          events->[0]{tags},
          in_process_scopes,
          map { $_->tags } @process_scopes,
        ],
        [
          {
            bla => 'blubb',
            runmode => 'mode1',
            'cgiapp.class' => 'My::Application',
          },
          1,
          {},
          {},
        ];
    };

    it 'passes the application in the hint' => sub {
      is_deeply \@hinted_apps, [['My::Application', 1]];
    };

    it 'sets server_name instead of tags' => sub {
      is_deeply
        [
          map {
            _is_root($_)
              ? $_->{attributes}{'server.address'}
              : $_->{server_name}
          } events->@*,
        ],
        [hostname, hostname];
    };

    it 'ends the root span with the http status' => sub {
      my $root = events->[1];
      is_deeply
        [
          $root->{name},
          $root->{attributes}{'sentry.segment.name.source'},
          status($root),
          http_status($root),
        ],
        ['GET My::Application#mode1', 'component', 'ok', 200];
    };
  };

  it 'leaves the application object to be freed after the request' => sub {
    my $app = My::Application->new;
    {
      local $ENV{REQUEST_METHOD} = 'GET';
      local $ENV{CGI_APP_RETURN_ONLY} = 1;
      $app->run;
    }

    weaken(my $weak_app = $app);
    undef $app;
    is $weak_app, undef;
  };

  describe 'initialization' => sub {
    it 'happens once as long as the options do not change' => sub {
      run_app('My::Application');
      my $first = refaddr(Sentry::SDK->get_client);
      run_app('My::Application');
      my $second = refaddr(Sentry::SDK->get_client);

      local $My::Application::OPTIONS{release} = '1.2.3';
      run_app('My::Application');
      my $third = refaddr(Sentry::SDK->get_client);

      is_deeply [$first == $second, $second == $third], [1, ''];
    };

    it 'tells options apart by value, also deep inside them' => sub {
      my @clients = map {
        local $My::Application::OPTIONS{traces_sample_rate} = $_->[0];
        local $My::Application::OPTIONS{ignore_errors} = $_->[1];
        run_app('My::Application');
        refaddr(Sentry::SDK->get_client);
      } [1, [qr/a/, 'b']],
        ['1', [qr/a/, 'b']],
        [1, [qr/a/, 'c']],
        [1, [qr/b/, 'c']];

      is_deeply [map { $clients[$_] == $clients[$_ + 1] } 0 .. 2],
        [!!1, !!0, !!0];
    };

    # In the scopes of the request: the options of the client stay as init
    # made them
    it 'keeps the client but uses the code references of every request' => sub {
      local @My::ApplicationWithClosure::SENT_BY;

      run_app('My::ApplicationWithClosure');
      my @first = map { refaddr $_ }
        Sentry::SDK->get_client,
        Sentry::SDK->get_client->get_options;
      run_app('My::ApplicationWithClosure');

      is_deeply
        [
          (
            map { refaddr $_ }
              Sentry::SDK->get_client,
              Sentry::SDK->get_client->get_options
          ),
          [
            map {
              $_ - $My::ApplicationWithClosure::SENT_BY[0]
            } @My::ApplicationWithClosure::SENT_BY,
          ],
          Sentry::SDK->get_isolation_scope->integration_data,
        ],
        [@first, [0, 1], {}];
    };

    # As the client kept its options before: no request is the right one
    it 'uses the code references of the latest request outside of requests' => sub {
      local @My::ApplicationWithClosure::SENT_BY;
      run_app('My::ApplicationWithClosure') for 1 .. 2;
      Sentry::SDK->capture_message('outside');

      is_deeply
        [
          map {
            $_ - $My::ApplicationWithClosure::SENT_BY[0]
          } @My::ApplicationWithClosure::SENT_BY,
        ],
        [0, 1, 1];
    };

    it 'happens again when SENTRY_* variables change' => sub {
      my @clients = map {
        run_app('My::Application', SENTRY_RELEASE => $_);
        refaddr(Sentry::SDK->get_client);
      } qw(1.0 1.0 2.0);

      is_deeply
        [
          $clients[0] == $clients[1],
          $clients[1] == $clients[2],
          $transport->events->[-1]{release},
        ],
        [1, '', '2.0'];
    };

    it 'ignores variables of options given and empty ones' => sub {
      local $My::Application::OPTIONS{release} = 'given';
      my @clients = map {
        run_app('My::Application', $_->%*);
        refaddr(Sentry::SDK->get_client);
      } { SENTRY_RELEASE => '1.0' },
        { SENTRY_RELEASE => '2.0' },
        { SENTRY_ENVIRONMENT => '' },
        {};

      is_deeply [map { $clients[$_] == $clients[0] } 1 .. 3], [!!1, !!1, !!1];
    };

    # Persistent processes run cgiapp_init at every request: an environment
    # unchanged is not parsed again
    it 'parses the environment only when it changes' => sub {
      run_app('My::Application', SENTRY_RELEASE => '1.0');
      my $first = refaddr(Sentry::SDK->get_client);
      my $parsed = spy('Sentry::Internal::Option', 'from_env');
      run_app('My::Application', SENTRY_RELEASE => '1.0');
      my $unchanged = scalar $parsed->calls->@*;
      run_app('My::Application', SENTRY_RELEASE => '2.0');

      is_deeply
        [
          $unchanged,
          scalar($parsed->calls->@*) > 0,
          refaddr(Sentry::SDK->get_client) == $first,
        ],
        [0, !!1, !!0];
    };

    it 'reports a variable changed to an invalid value' => sub {
      run_app('My::Application');
      my (undef, $stderr) = run_app_with_stderr(
        'My::Application',
        SENTRY_SEND_DEFAULT_PII => 'maybe',
      );

      is_deeply [$stderr, !!Sentry::SDK->get_client->is_active],
        [
          '[Sentry] ERROR: CGI::Application::Plugin::Sentry could not ' .
            q{initialize Sentry::SDK, serving requests without it: } .
            q{Invalid SENTRY_SEND_DEFAULT_PII 'maybe': not a flag } .
            "(true/false, t/f, yes/no, y/n, on/off, 1/0)\n",
          !!0,
        ];
    };

    # The request goes on; a misconfiguration in a request is told once
    # per process, not at every request
    it 'lets requests answer without Sentry if init fails, telling it once' => sub {
      Sentry::SDK->init({ dsn => '' });
      my $inits = spy('Sentry::SDK', 'init');
      local $My::Application::OPTIONS{max_request_body_size} = 'never';
      local $My::Application::OPTIONS{traces_sample_rate} = 'often';
      my @runs = map { [run_app_with_stderr('My::Application')] } 1 .. 2;

      is_deeply
        [@runs, scalar $inits->calls->@*, !!Sentry::SDK->get_client->is_active],
        [
          [
            "Content-Type: text/html; charset=ISO-8859-1\r\n\r\nabc",
            '[Sentry] ERROR: CGI::Application::Plugin::Sentry could not ' .
              'initialize Sentry::SDK, serving requests without it: ' .
              q{Invalid option max_request_body_size, 'never': } .
              "not one of none, small, medium, always\n" .
              q{Invalid option traces_sample_rate, 'often': } .
              "not a number between 0 and 1\n",
          ],
          ["Content-Type: text/html; charset=ISO-8859-1\r\n\r\nabc", ''],
          1,
          !!0,
        ];
    };

    it 'initializes the SDK for an application embedded in one without' => sub {
      Sentry::SDK->init({ dsn => '' });
      run_app('My::EmbeddingApplication');

      is_deeply summaries, [
        {
          type => 'event',
          message => 'hello',
          transaction => 'GET My::EmbeddingApplication#page',
          status => undef,
          user => undef,
        },
      ];
    };

    it 'turns the SDK off if init fails on changed options' => sub {
      run_app('My::Application');
      my $previous = Sentry::SDK->get_client;
      my $closes = spy('Sentry::Client', 'close');
      local $My::Application::OPTIONS{traces_sample_rate} = 'seldom';
      my @run = run_app_with_stderr('My::Application');

      is_deeply
        [
          \@run,
          [map { refaddr $_->[0] } $closes->calls->@*],
          !!Sentry::SDK->get_client->is_active,
          ref Sentry::SDK->get_global_scope->client,
        ],
        [
          [
            "Content-Type: text/html; charset=ISO-8859-1\r\n\r\nabc",
            '[Sentry] ERROR: CGI::Application::Plugin::Sentry could not ' .
              'initialize Sentry::SDK, serving requests without it: ' .
              q{Invalid option traces_sample_rate, 'seldom': } .
              "not a number between 0 and 1\n",
          ],
          [refaddr $previous],
          !!0,
          'Sentry::Client::NoOp',
        ];
    };

    # Setting up the integrations fails after init replaced the client:
    # init logs it, the previous client is closed with its queued events
    it 'keeps the new client if setting up fails late' => sub {
      run_app('My::Application');
      my $previous = Sentry::SDK->get_client;
      my $closes = spy('Sentry::Client', 'close');
      stub('Sentry::Internal::Client::Core', 'setup_integrations', sub {
        die "broken\n";
      });
      local $My::Application::OPTIONS{release} = 'late';
      my (undef, $stderr) = run_app_with_stderr('My::Application');

      is_deeply
        [
          scalar(
            grep { refaddr $_->[0] == refaddr $previous } $closes->calls->@*
          ),
          !!Sentry::SDK->get_client->is_active,
          [$stderr =~ /^(\[Sentry\] ERROR: .*)$/mg],
        ],
        [
          1,
          !!1,
          ['[Sentry] ERROR: Setting up the integrations failed: broken'],
        ];
    };

    it 'initializes the SDK again once the options are fixed' => sub {
      local $My::Application::OPTIONS{traces_sample_rate} = 'rarely';
      run_app_with_stderr('My::Application');
      $My::Application::OPTIONS{traces_sample_rate} = 1;
      run_app('My::Application');

      is !!Sentry::SDK->get_client->is_active, !!1;
    };

    it 'is left to other applications without options' => sub {
      run_app('My::Application');
      my $client = refaddr(Sentry::SDK->get_client);
      run_app('My::ApplicationWithoutOptions');

      is_deeply [refaddr(Sentry::SDK->get_client), scalar events->@*],
        [$client, 4];
    };

    # In a new process: the plugin remembers its own initialization
    it 'keeps a client the application initialized itself' => sub {
      my $code = <<~'PERL';
        package My::App;
        use parent 'CGI::Application';
        use CGI::Application::Plugin::Sentry;
        sub setup ($self) { $self->run_modes(start => sub {''}) }

        package main;
        $ENV{CGI_APP_RETURN_ONLY} = 1;
        Sentry::SDK->init({ dsn => 'https://key@example.com/1', release => 'own',
          auto_session_tracking => 0 });
        My::App->new->run;
        print Sentry::SDK->get_client->get_options->{release} // 'none';
        PERL
      open my $child,
        '-|',
        $^X,
        (map { "-I$_" } grep { !ref } @INC),
        '-MSentry::Internal::Base',
        '-MSentry::SDK',
        '-e',
        $code or die "Cannot run perl: $!";
      my $release = do {
        local $/;
        <$child>;
      };
      close $child;

      is_deeply [$release, $?], ['own', 0];
    };

    # The SDK is initialized in prerun, after the first application object
    # was created: that request begins there, the following ones before
    # their object is created, with what it calls
    it 'traces the requests of a PSGI application from the first' => sub {
      return pass 'needs CGI::PSGI and Plack' if !eval {
        require CGI::PSGI;
        require Plack::Middleware::SentrySDK;
      };
      my $code = <<~'PERL';
        package My::App;
        use parent 'CGI::Application';
        use CGI::Application::Plugin::Sentry;
        use Sentry::Instrumentation;
        use Sentry::Transport::Memory;
        our $Transport;
        sub cgiapp_init ($self, @) {
          Sentry::Instrumentation->new->in_span(
            { description => 'configuration' }, sub { });
          $self->param(sentry_options => { dsn => 'https://key@example.com/1',
            traces_sample_rate => 1, auto_session_tracking => 0,
            transport => ($Transport //= Sentry::Transport::Memory->new) });
        }
        sub setup ($self) { $self->run_modes(start => sub {''}) }

        package main;
        use Local::Recorded qw(discards sent_spans spans_of);
        use Sentry::Internal::JSON qw(encode_json);
        my $app = My::App->psgi_app;
        for (1, 2) {
          my $body = $app->({ 'psgi.version' => [1, 1], 'psgi.input' => \*STDIN,
            'psgi.errors' => \*STDERR, 'psgi.url_scheme' => 'http',
            REQUEST_METHOD => 'GET', SERVER_NAME => 'example.com',
            SERVER_PORT => 80 })->[2];
          $body->close if ref $body ne 'ARRAY';
        }
        print encode_json([
          (map { [$_->{name}, spans_of($_)] } grep { $_->{is_segment} }
            sent_spans->@*),
          discards
        ]);
        PERL
      open my $child,
        '-|',
        $^X,
        (map { "-I$_" } grep { !ref } @INC),
        '-MSentry::Internal::Base',
        '-MSentry::SDK',
        '-e',
        $code or die "Cannot run perl: $!";
      my $sent = do {
        local $/;
        <$child>;
      };
      close $child;

      is_deeply [Sentry::Internal::JSON::decode_json($sent), $?],
        [
          [
            ['GET My::App#start', []],
            [
              'GET My::App#start',
              [[undef, 'configuration', 'ok', 'auto', 'root']],
            ],
            [],
          ],
          0,
        ];
    };

    it 'keeps a given server_name' => sub {
      local $My::Application::OPTIONS{server_name} = 'web-1';
      run_app('My::Application');

      is events->[0]{server_name}, 'web-1';
    };
  };

  describe 'http status' => sub {
    it 'is taken from the headers' => sub {
      run_app('My::Application', QUERY_STRING => 'rm=not_found');
      run_app('My::Application', QUERY_STRING => 'rm=redirect_away');

      is_deeply [map { [http_status($_), status($_)] } events->@*],
        [[404, 'error'], [302, 'ok']];
    };

    it 'is not set when the application prints the headers' => sub {
      run_app('My::Application', QUERY_STRING => 'rm=prints_headers');

      is_deeply [http_status(events->[0])], [undef];
    };
  };

  describe 'request scopes' => sub {
    it 'send the root span of a request exiting in teardown' => sub {
      my $sent = File::Temp->new;
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        Sentry::Internal::AtExit->register(
          Sentry::Internal::AtExit::FLUSH + 1,
          'what was sent',
          sub {
            open my $fh, '>', $sent->filename or die "$sent: $!";
            print {$fh} Sentry::Internal::JSON::encode_json(summaries());
            close $fh or die "$sent: $!";
          },
        );
        eval { run_app('My::ApplicationExiting') };
        POSIX::_exit(1); # only if it did not exit
      }
      waitpid $pid, 0;

      is_deeply
        [
          $? >> 8,
          Sentry::Internal::JSON::decode_json(
            do {
              local $/ = undef;
              readline $sent;
            },
          ),
        ],
        [
          0,
          [
            {
              type => 'event',
              message => 'hello',
              transaction => 'GET My::ApplicationExiting#mode1',
              status => undef,
              user => undef,
            },
            {
              type => 'root',
              message => undef,
              transaction => 'GET My::ApplicationExiting#mode1',
              status => 'ok',
              user => undef,
            },
          ],
        ];
    };

    it 'end each request of an object serving several' => sub {
      my $app = My::ApplicationReused->new;
      run_app($app, QUERY_STRING => 'rm=remembers');
      eval {
        run_app($app, QUERY_STRING => 'rm=mode1&die_in_prerun=1');
        1;
      } and fail 'run must die';
      my $sent_after_failure = events->@*;
      run_app($app, QUERY_STRING => 'rm=mode1');

      my $remembered = { id => 'remembered' };
      is_deeply [$sent_after_failure, summaries, in_process_scopes],
        [
          4,
          [
            {
              type => 'event',
              message => 'remembers',
              transaction => 'GET My::ApplicationReused#remembers',
              status => undef,
              user => $remembered,
            },
            {
              type => 'root',
              message => undef,
              transaction => 'GET My::ApplicationReused#remembers',
              status => 'ok',
              user => 'remembered',
            },
            {
              type => 'event',
              message => 'prerun failed',
              transaction => 'GET My::ApplicationReused#mode1',
              status => undef,
              user => undef,
            },
            {
              type => 'root',
              message => undef,
              transaction => 'GET My::ApplicationReused#mode1',
              status => 'error',
              user => undef,
            },
            {
              type => 'event',
              message => 'hello',
              transaction => 'GET My::ApplicationReused#mode1',
              status => undef,
              user => undef,
            },
            {
              type => 'root',
              message => undef,
              transaction => 'GET My::ApplicationReused#mode1',
              status => 'ok',
              user => undef,
            },
          ],
          1,
        ];
    };

    it 'keep the data of requests apart' => sub {
      run_app('My::Application', QUERY_STRING => 'rm=remembers');
      run_app('My::Application', QUERY_STRING => 'rm=mode1');
      my @messages = grep { $_->{message} } events->@*;

      is_matching
        [
          (
            map {
              {
                message => $_->{message},
                user => $_->{user},
                tags => $_->{tags},
                breadcrumbs => $_->{breadcrumbs},
              }
            } @messages
          ),
          Sentry::SDK->get_isolation_scope->user,
        ],
        [
          {
            message => 'remembers',
            user => { id => 'remembered' },
            tags => {
              bla => 'blubb',
              remembered => 1,
              runmode => 'remembers',
              'cgiapp.class' => 'My::Application',
            },
            breadcrumbs => {
              values => [{ message => 'remembered', timestamp => timestamp() }],
            },
          },
          {
            message => 'hello',
            user => undef,
            tags => {
              bla => 'blubb',
              runmode => 'mode1',
              'cgiapp.class' => 'My::Application',
            },
            breadcrumbs => undef,
          },
          undef,
        ];
    };

    it 'do not carry the last event id of the process' => sub {
      Sentry::SDK->get_isolation_scope->capture_message('of the process');
      my $out = run_app('My::Application', QUERY_STRING => 'rm=last_event');
      Sentry::SDK->get_isolation_scope->forget_last_event_id;

      like $out, qr/\nnone\z/;
    };

    it 'are left even if ending the span fails' => sub {
      stub('Sentry::Tracing::Span', 'end', sub { die "boom\n" });

      # run_app dies with what the application wrote to STDERR
      my $stderr =
        eval {
          run_app('My::Application');
          '';
        } // $@;

      is_deeply [$stderr =~ /(Sentry::SDK failed: boom)/, in_process_scopes],
        ['Sentry::SDK failed: boom', 1];
    };
  };

  describe 'exceptions' => sub {
    my $mechanism = { type => 'auto.http.cgi_application', handled => !!0 };

    it 'are captured as unhandled with error_mode' => sub {
      my $out = run_app(
        'My::ApplicationWithErrorMode',
        QUERY_STRING => 'rm=dies',
      );

      is_deeply
        [
          $out =~ /(error: oops)/,
          $hints[0]{mechanism},
          status(events->[1]),
          http_status(events->[1]),
          in_process_scopes,
        ],
        ['error: oops', $mechanism, 'error', 500, 1];
    };

    it 'are captured as unhandled without error_mode' => sub {
      eval {
        run_app('My::Application', QUERY_STRING => 'rm=dies');
        1;
      } and fail 'run must die';

      is_deeply
        [
          scalar events->@*,
          $hints[0]{mechanism},
          status(events->[1]),
          in_process_scopes,
        ],
        [2, $mechanism, 'error', 1];
    };

    # Only server errors count as failures
    it 'are answers if error_mode answers with a client error' => sub {
      run_app('My::ApplicationWithNotFoundErrors', QUERY_STRING => 'rm=dies');

      is_deeply [map { [$_->{type}, status($_), http_status($_)] } events->@*],
        [['root', 'error', 404]];
    };

    it 'are answers if error_mode answers with a redirect' => sub {
      stub('My::ApplicationWithNotFoundErrors', 'error_page', sub ($self, $) {
        $self->header_type('redirect');
        $self->header_props(-url => 'https://example.com/login');
        return '';
      });
      run_app('My::ApplicationWithNotFoundErrors', QUERY_STRING => 'rm=dies');

      is_deeply [map { [$_->{type}, status($_), http_status($_)] } events->@*],
        [['root', 'ok', 302]];
    };

    # Decided after error_mode, from where the exception was thrown
    it 'answered with a server error keep the stack of the run mode' => sub {
      run_app('My::ApplicationWithErrorMode', QUERY_STRING => 'rm=dies');

      is_deeply
        [throw_frame(events->[0])->@{qw(function lineno)}, events->[1]{type}],
        ['Fixture::CGIApplicationPlugin::dies', 9, 'root'];
    };

    it 'are captured once if error_mode dies with them' => sub {
      stub(
        'My::ApplicationWithNotFoundErrors',
        'error_page',
        sub ($self, $error) { die "error page failed\n" },
      );
      eval {
        run_app('My::ApplicationWithNotFoundErrors', QUERY_STRING => 'rm=dies');
        1;
      } and fail 'run must die';

      is_deeply
        [
          map {
            [
              $_->{type} // 'event',
              ($_->{exception} || { values => [{}] })->{values}[-1]{value},
              status($_),
            ]
          } events->@*,
        ],
        [['event', 'oops', undef], ['root', undef, 'error']];
    };

    # A common error_mode answers some exceptions and rethrows the rest
    it 'rethrown by error_mode keep the stack of the run mode' => sub {
      stub(
        'My::ApplicationWithNotFoundErrors',
        'error_page',
        sub ($self, $error) { die $error },
      );
      eval {
        run_app('My::ApplicationWithNotFoundErrors', QUERY_STRING => 'rm=dies');
        1;
      } and fail 'run must die';

      is_deeply
        [
          map { throw_frame($_)->@{qw(function lineno)} }
            grep { !$_->{type} }
            events->@*,
        ],
        ['Fixture::CGIApplicationPlugin::dies', 9];
    };

    it 'answered do not stand for a later failure' => sub {
      stub('My::ApplicationWithNotFoundErrors', 'cgiapp_postrun', sub {
        die "postrun failed\n";
      });
      eval {
        run_app('My::ApplicationWithNotFoundErrors', QUERY_STRING => 'rm=dies');
        1;
      } and fail 'run must die';

      is_deeply
        [
          map {
            [
              $_->{type} // 'event',
              ($_->{exception} || { values => [{}] })->{values}[-1]{value},
            ]
          } events->@*,
        ],
        [['event', 'postrun failed'], ['root', undef]];
    };

    it 'fail requests whose error_mode sets no status' => sub {
      stub(
        'My::ApplicationWithNotFoundErrors',
        'error_page',
        sub ($self, $error) { "error: $error" },
      );
      run_app('My::ApplicationWithNotFoundErrors', QUERY_STRING => 'rm=dies');

      is_deeply [status(events->[1]), http_status(events->[1])], ['error', 200];
    };

    it 'are sent with their mechanism' => sub {
      run_app('My::ApplicationWithErrorMode', QUERY_STRING => 'rm=dies');

      # A JSON boolean: as which value it compares depends on the JSON module
      is_deeply thrown_exception(events->[0])->{mechanism}, {
        $mechanism->%*,
        handled => json_false,
      };
    };

    it 'outside of run modes are captured and end the request' => sub {
      eval {
        run_app('My::ApplicationDyingInPrerun');
        1;
      } and fail 'run must die';

      is_deeply
        [
          [map { $_->{type} // 'event' } events->@*],
          thrown_exception(events->[0])->{value},
          $hints[0]{mechanism},
          status(events->[1]),
          events->[1]{name},
          in_process_scopes,
        ],
        [
          ['event', 'root'],
          'prerun failed',
          $mechanism,
          'error',
          'GET My::ApplicationDyingInPrerun#mode1',
          1,
        ];
    };

    # CGI::Application dies with "Error executing class callback in prerun
    # stage: $@" from call_hook, the same place for every callback
    it 'in callbacks are reported where the callback threw them' => sub {
      eval {
        run_app('My::ApplicationDyingInPrerun');
        1;
      } and fail 'run must die';

      my $exception = thrown_exception(events->[0]);
      is_deeply
        {
          value => $exception->{value},
          frame => {
            $exception->{stacktrace}{frames}[-1]->%{qw(function lineno)}
          },
        },
        {
          value => 'prerun failed',
          frame => {
            function => 'Fixture::CGIApplicationPlugin::fails_in_prerun',
            lineno => 14,
          },
        };
    };

    it 'in callbacks of nested hooks are reported as thrown' => sub {
      eval {
        run_app('My::ApplicationDyingInNestedHook');
        1;
      } and fail 'run must die';

      is thrown_exception(events->[0])->{value}, 'nested failed';
    };

    it 'in callbacks keep the message of CGI::Application if unseen' => sub {
      eval {
        run_app('My::ApplicationDyingInPrerunUnseen');
        1;
      } and fail 'run must die';

      is thrown_exception(events->[0])->{value},
        'Error executing class callback in prerun stage: unseen prerun failure';
    };

    # The message holds only its text, e.g. "...::PrerunError=HASH(...)"
    it 'in callbacks are reported as the object thrown' => sub {
      eval {
        run_app('My::ApplicationDyingInPrerunWithObject');
        1;
      } and fail 'run must die';

      is_deeply
        [
          map {
            {
              type => $_->{type},
              value => $_->{value},
              frame => { $_->{stacktrace}{frames}[-1]->%{qw(function lineno)} },
            }
          } events->[0]{exception}{values}->@*,
        ],
        [
          {
            type => 'Fixture::CGIApplicationPlugin::PrerunError',
            value => 'prerun object failed',
            frame => {
              function => 'Fixture::CGIApplicationPlugin::fails_in_prerun_with_object',
              lineno => 18,
            },
          },
        ];
    };

    # As captured, as a Mojo::Exception Mojolicious made of a string
    it 'in callbacks are handed to before_send as call_hook threw them' => sub {
      eval {
        run_app('My::ApplicationDyingInPrerunWithObject');
        1;
      } and fail 'run must die';

      like $hints[0]{original_exception},
        qr/\AError executing class callback in prerun stage: Fixture::CGIApplicationPlugin::PrerunError=/;
    };

    # As the event reports them
    it 'in callbacks are ignored by their class' => sub {
      local $My::Application::OPTIONS{ignore_errors} = [
        'Fixture::CGIApplicationPlugin::PrerunError',
      ];
      eval {
        run_app('My::ApplicationDyingInPrerunWithObject');
        1;
      } and fail 'run must die';

      is_deeply [grep { $_->{type} eq 'event' } events->@*], [];
    };

    # In a persistent process they may hold on to the application
    for my $app (
      'My::ApplicationDyingInPrerunWithObject',
      'My::ApplicationDyingInNestedHookWithObject',
    ) {
      it "in callbacks are not kept after the request ($app)" => sub {
        my $thrown;
        my $keeping = stub(
          'Fixture::CGIApplicationPlugin::PrerunError',
          'new',
          sub ($class) {
            my $exception = bless {}, $class;
            weaken($thrown = $exception);
            return $exception;
          },
        );
        eval {
          run_app($app);
          1;
        } and fail 'run must die';
        @hints = ();

        is_deeply [thrown_exception(events->[0])->{type}, $thrown],
          ['Fixture::CGIApplicationPlugin::PrerunError', undef];
      };
    }

    # Its new must not release what run still needs
    it 'in callbacks are reported as the object after another new' => sub {
      run_app('My::ApplicationReportingHookFailureLater');

      is_deeply [map { $_->{type} } events->[0]{exception}{values}->@*],
        ['Fixture::CGIApplicationPlugin::PrerunError'];
    };

    it 'in callbacks of nested hooks are reported as the object thrown' => sub {
      eval {
        run_app('My::ApplicationDyingInNestedHookWithObject');
        1;
      } and fail 'run must die';

      is_deeply
        [
          map {
            {
              $_->%{qw(
                type value
              )}, lineno => $_->{stacktrace}{frames}[-1]{lineno}
            }
          } events->[0]{exception}{values}->@*,
        ],
        [
          {
            type => 'Fixture::CGIApplicationPlugin::PrerunError',
            value => 'prerun object failed',
            lineno => 23,
          },
        ];
    };
  };

  describe 'request data' => sub {
    it 'is only collected when an event or a recorded span needs it' => sub {
      my $bodies = spy(
        'Sentry::Instrumentation::Web::RequestData::CGI',
        'body',
      );
      local $My::Application::OPTIONS{traces_sample_rate} = 0;

      run_app('My::Application', QUERY_STRING => 'rm=not_found');
      my $without_events = $bodies->calls;
      run_app('My::Application');

      is_deeply
        [
          $without_events,
          scalar $bodies->calls->@*,
          events->[0]{request}{method},
        ],
        [[], 1, 'GET'];
    };

    it 'is left out if collecting it fails' => sub {
      stub('Sentry::Instrumentation::Web::RequestData::CGI', 'headers', sub {
        die "broken query\n";
      });

      # run_app dies with what the application wrote to STDERR
      my $stderr =
        eval {
          run_app('My::ApplicationWithErrorMode', QUERY_STRING => 'rm=dies');
          '';
        } // $@;

      is_deeply
        [
          [map { [$_->{type} // 'event', $_->{request}] } events->@*],
          $stderr =~ /(failed to collect the request data: broken query)/,
        ],
        [
          [['event', undef], ['root', undef]],
          'failed to collect the request data: broken query',
        ];
    };

    it 'filters credentials and personal data' => sub {
      my $request = post_request(
        HTTP_AUTHORIZATION => 'Basic abc',
        HTTP_COOKIE => 'session=abc',
        QUERY_STRING => 'token=abc&page=2',
        CONTENT_TYPE => 'application/x-www-form-urlencoded',
        body => 'user=jane&password=secret',
        SERVER_NAME => 'example.com',
        DB_PASSWORD => 'secret',
      );

      is_deeply [$request->@{qw(query_string data cookies headers env)}],
        [
          { token => '[Filtered]', page => 2 },
          { user => 'jane', password => '[Filtered]' },
          undef,
          {
            Host => 'example.com',
            Authorization => '[Filtered]',
            Cookie => '[Filtered]',
            'Content-Type' => 'application/x-www-form-urlencoded',
            'Content-Length' => 25,
          },
          { SERVER_NAME => 'example.com' },
        ];
    };

    it 'contains scrubbed JSON bodies of POST and PUT' => sub {
      my %json = (
        CONTENT_TYPE => 'application/json; charset=utf-8',
        body => '{"user":"jane","password":"secret"}',
      );
      my $post = post_request(%json);
      $transport->clear;
      my $put = post_request(%json, REQUEST_METHOD => 'PUT');

      my $data = { user => 'jane', password => '[Filtered]' };
      is_deeply [$post->{data}, $put->{data}], [$data, $data];
    };

    it 'leaves out other bodies' => sub {
      my $request = post_request(
        CONTENT_TYPE => 'text/plain',
        body => 'password=secret',
      );

      is_deeply $request->{data}, undef;
    };

    it 'leaves out uploads' => sub {
      my $body = join "\r\n",
        '--XX',
        'Content-Disposition: form-data; name="file"; filename="a.txt"',
        'Content-Type: text/plain',
        '',
        'content',
        '--XX',
        'Content-Disposition: form-data; name="name"',
        '',
        'jane',
        '--XX--',
        '';
      my $request = post_request(
        CONTENT_TYPE => 'multipart/form-data; boundary=XX',
        body => $body,
      );

      is_deeply $request->{data}, { name => 'jane' };
    };
  };

  describe 'sending' => sub {
    my $sender;

    before each => sub {
      $sender = Mock::Sentry::Delivery->new;
      $transport = Sentry::Transport::Http->new(
        dsn => Sentry::DSN->parse('https://key@example.com/1')->value,
        delivery => $sender,
        loop_delivery => $sender->loop,
      );
    };

    it 'happens once the printed response is flushed' => sub {
      my $out = File::Temp->new;
      my @printed_when_sending;
      my $send = \&Mock::Sentry::Delivery::send;
      stub('Mock::Sentry::Delivery', 'send', sub ($self, $request) {
        push @printed_when_sending, -s $out->filename;
        return $self->$send($request);
      });

      {
        open my $stdout, '>', $out->filename or die $!;
        local *STDOUT = $stdout;
        local %ENV = (
          %ENV,
          HTTP_HOST => 'example.com',
          REQUEST_METHOD => 'GET',
        );
        delete local $ENV{CGI_APP_RETURN_ONLY};
        delete local $ENV{SENTRY_DSN};
        CGI::initialize_globals();
        My::Application->new->run;
      }

      my $printed = -s $out->filename;
      is_deeply [$printed > 0, \@printed_when_sending],
        [1, [$printed, $printed]];
    };

    it 'happens after run() has produced the response' => sub {
      my ($torn_down, @torn_down_when_sending);
      local $My::Application::On_teardown = sub { $torn_down = 1 };
      my $send = \&Mock::Sentry::Delivery::send;
      stub('Mock::Sentry::Delivery', 'send', sub ($self, $request) {
        push @torn_down_when_sending, $torn_down;
        return $self->$send($request);
      });

      my $out = run_app('My::Application');

      is_deeply
        [
          !!($out =~ /abc\z/),
          [
            map {
              $_->{envelope}{items}[0]{header}{type}
            } $sender->requests->@*,
          ],
          \@torn_down_when_sending,
        ],
        [!!1, ['event', 'span'], [1, 1]];
    };
  };

  describe 'sending after run() died' => sub {
    my $sender;

    before each => sub {
      $sender = Mock::Sentry::Delivery->new;
      $transport = Sentry::Transport::Http->new(
        dsn => Sentry::DSN->parse('https://key@example.com/1')->value,
        delivery => $sender,
        loop_delivery => $sender->loop,
      );
    };

    it 'sends before the exception leaves run' => sub {
      eval {
        run_app('My::Application', QUERY_STRING => 'rm=dies');
        1;
      } and fail 'run must die';

      is_deeply
        [map { $_->{envelope}{items}[0]{header}{type} } $sender->requests->@*],
        ['event', 'span'];
    };
  };

  describe 'without a DSN' => sub {
    it 'serves the request' => sub {
      is run_app('My::ApplicationWithoutDsn'),
        "Content-Type: text/html; charset=ISO-8859-1\r\n\r\nabc";
    };
  };
};

runtests;
