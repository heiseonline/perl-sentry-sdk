use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use CGI;
use Capture::Tiny qw(capture capture_stderr);
use Local::Sent   qw(payloads_sent);
use Sentry::Runtime;
use Sentry::SDK;
use Sentry::Transport::Memory;
use Sentry::Transport::Queue;

# A process of its own: no application here loads
# CGI::Application::Plugin::Sentry, as in applications that cannot be changed

my $transport;

my $Has_cgi_psgi = eval { require CGI::PSGI; 1 };

{

  package My::Plain;
  use Sentry::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes([qw(hello dies throws errsv)]);
  }

  sub hello ($self) {
    Sentry::SDK->capture_message('hello');
    return 'hello';
  }

  sub dies ($self) { die "oops\n" }

  # Shows the $@ it got, leaves its own
  sub errsv ($self) {
    my $seen = $@;
    eval { die "own\n" };
    return "seen: $seen";
  }

  # Carp trusts subclasses: croak in run reports their caller
  sub serve ($class) { return $class->new->run }

  # An exception object without a stack trace of its own, e.g.
  # Template::Exception
  sub throws ($self) { level1() }
  sub level1         { level2() }
  sub level2         { level3() }
  sub level3         { die bless { message => 'deep' }, 'My::Error' }
}

{

  # Serves every run mode it lacks
  package My::Autoloading;
  use Sentry::Base 'My::Plain';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes(hello => 'hello', AUTOLOAD => 'fallback');
  }

  sub fallback ($self, $rm) { return "no $rm" }
}

{

  # As authentication plugins send to a login page
  package My::Redirecting;
  use Sentry::Base 'My::Plain';

  sub cgiapp_prerun ($self, $rm) { $self->prerun_mode('hello') }
}

{

  # Groups its requests by page, renaming them the ways an application can
  package My::Renaming;
  use Sentry::Base 'My::Plain';

  my %rename = (
    configure_scope => sub ($name) {
      Sentry::SDK->configure_scope(sub ($scope) {
        $scope->set_transaction_name($name);
      });
    },
    current_scope => sub ($name) {
      Sentry::SDK->get_current_scope->set_transaction_name($name);
    },
    sdk  => sub ($name) { Sentry::SDK->set_transaction_name($name) },
    span => sub ($name) {
      Sentry::SDK->get_current_span->transaction->set_name($name);
    },
  );

  sub setup ($self) {
    $self->start_mode('page');
    $self->run_modes([qw(page dies)]);
  }

  # Before the integration names the request after the run mode prerun
  # chose
  sub cgiapp_prerun ($self, $rm) {
    _rename($self) if $self->query->param('in_prerun');
  }

  sub page ($self) {
    _rename($self) if !$self->query->param('in_prerun');
    Sentry::SDK->capture_message('page');
    return 'page';
  }

  sub dies ($self) {
    _rename($self);
    die "oops\n";
  }

  sub _rename ($self) {
    my $via = $self->query->param('via') // return;
    $rename{$via}->($self->query->request_method . ' My::Page');
  }
}

{

  # Run modes as anonymous subroutines
  package My::Callbacks;
  use Sentry::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('start');
    $self->run_modes(
      start => sub ($self) { die "start failed\n" },
      other => sub ($self) { die "other failed\n" },
      later => \&_shared,
      also  => \&_shared,
    );
  }
}

{

  package My::Callbacks;
  *_shared = sub ($self) { die "shared failed\n" };
}

{

  package My::DyingSetup;
  use Sentry::Base 'My::Plain';

  sub setup ($self) { die "setup failed\n" }
}

{

  # A STDOUT whose flushing fails, e.g. of a client gone away
  package Local::FailingFlush;

  sub TIEHANDLE ($class)       { bless {}, $class }
  sub PRINT     ($self, @data) { @data or die "cannot flush\n" }
}

sub run_app ($class, %env) {
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST           => 'example.com',
    REQUEST_METHOD      => 'GET',
    %env,
  );
  CGI::initialize_globals();
  my ($out, $err, $response) = capture { $class->new->run };
  return $response;
}

sub _exception ($event) {
  return $event->{exception} ? $event->{exception}{values}[-1] : {};
}

sub summaries () {
  return [
    map { {
      type      => $_->{type} // 'event',
      name      => $_->{transaction},
      message   => $_->{message} // _exception($_)->{value},
      mechanism => _exception($_)->{mechanism}{type},
      status    => $_->{contexts}{trace}{status},
    } } payloads_sent($transport)->@*
  ];
}

sub named () {
  return [
    map { [$_->{type} // 'event', $_->@{qw(transaction transaction_info)}] }
      payloads_sent($transport)->@*
  ];
}

describe 'Sentry::Integration::CGIApplication' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
  };

  it 'instruments applications without the plugin' => sub {
    run_app('My::Plain');

    is_deeply summaries,
      [
        {
          type      => 'event',
          name      => 'My::Plain#hello',
          message   => 'hello',
          mechanism => undef,
          status    => undef,
        },
        {
          type      => 'transaction',
          name      => 'My::Plain#hello',
          message   => undef,
          mechanism => undef,
          status    => 'ok',
        },
      ];
  };

  it 'names the request after the run mode prerun chose' => sub {
    run_app('My::Redirecting', QUERY_STRING => 'rm=dies');

    is_deeply [map { [$_->{transaction}, $_->{tags}{runmode}] }
        payloads_sent($transport)->@*],
      [['My::Redirecting#hello', 'hello'], ['My::Redirecting#hello', 'hello']];
  };

  it 'names a request for a run mode the application lacks AUTOLOAD' => sub {
    my $response = run_app('My::Autoloading', QUERY_STRING => 'rm=x1234');
    run_app('My::Autoloading', QUERY_STRING => 'rm=hello');

    is_deeply [
      $response =~ /(no x1234)\z/,
      map { [$_->{transaction}, $_->{tags}{runmode}, $_->{contexts}{cgiapp}] }
        payloads_sent($transport)->@*
      ],
      [
        'no x1234',
        [
          'My::Autoloading#AUTOLOAD', 'AUTOLOAD',
          { requested_run_mode => 'x1234' }
        ],
        ['My::Autoloading#hello', 'hello', undef],
        ['My::Autoloading#hello', 'hello', undef],
      ];
  };

  # Sentry groups frames by function: all would look alike
  it 'names anonymous run modes after them' => sub {
    for my $mode (qw(start other later)) {
      eval { run_app('My::Callbacks', QUERY_STRING => "rm=$mode"); 1 }
        and fail 'run must die';
    }

    is_deeply [map { _exception($_)->{stacktrace}{frames}[-1]{function} }
      grep { !$_->{type} } payloads_sent($transport)->@*],
      [
        'My::Callbacks::start (run mode)',
        'My::Callbacks::other (run mode)',
        'My::Callbacks::also (run mode)',
      ];
  };

  describe 'requests the application renamed' => sub {
    for my $via (qw(configure_scope current_scope sdk span)) {
      it "carry the name, set with $via" => sub {
        run_app('My::Renaming', QUERY_STRING => "via=$via");

        is_deeply named,
          [
            ['event',       'GET My::Page', undef],
            ['transaction', 'GET My::Page', { source => 'custom' }],
          ];
      };
    }

    it 'keep the name the application gave before the run mode' => sub {
      run_app('My::Renaming',
        QUERY_STRING => 'via=configure_scope&in_prerun=1');

      is_deeply named,
        [
          ['event',       'GET My::Page', undef],
          ['transaction', 'GET My::Page', { source => 'custom' }],
        ];
    };

    it 'carry the name to the error of the request' => sub {
      eval {
        run_app('My::Renaming',
          QUERY_STRING => 'rm=dies&via=configure_scope');
        1;
      } and fail 'run must die';

      is_deeply named,
        [
          ['event',       'GET My::Page', undef],
          ['transaction', 'GET My::Page', { source => 'custom' }],
        ];
    };

    it 'are named after the run mode otherwise' => sub {
      run_app('My::Renaming');

      is_deeply named,
        [
          ['event',       'My::Renaming#page', undef],
          ['transaction', 'My::Renaming#page', { source => 'component' }],
        ];
    };
  };

  it 'reports where an object without a stack trace was thrown' => sub {
    eval { run_app('My::Plain', QUERY_STRING => 'rm=throws'); 1 }
      and fail 'run must die';

    my ($event) = grep { $_->{exception} } payloads_sent($transport)->@*;
    my @frames = _exception($event)->{stacktrace}{frames}->@*;
    is_deeply [map { $_->{function} } @frames[-4 .. -1]],
      [map {"My::Plain::$_"} qw(throws level1 level2 level3)];
  };

  it 'leaves $@ to run modes and their caller as without it' => sub {
    my $errsv = sub () {
      local %ENV = (
        %ENV,
        CGI_APP_RETURN_ONLY => 1,
        HTTP_HOST           => 'example.com',
        REQUEST_METHOD      => 'GET',
        QUERY_STRING        => 'rm=errsv',
      );
      CGI::initialize_globals();
      local $@ = "earlier\n";
      my $response = My::Plain->new->run;
      return [$response =~ /(seen: .*)\z/s, $@];
    };
    my $with_sdk = $errsv->();
    Sentry::SDK->init({ transport => $transport, default_integrations => 0 });

    is_deeply $with_sdk, $errsv->();
  };

  it 'captures exceptions of run modes' => sub {
    eval { run_app('My::Plain', QUERY_STRING => 'rm=dies'); 1 }
      and fail 'run must die';

    is_deeply [map { [$_->@{qw(type mechanism status)}] } summaries->@*],
      [
        ['event',       'auto.http.cgi_application', undef],
        ['transaction', undef,                       'internal_error'],
      ];
  };

  # As without the SDK: the error is captured in CGI::Application's error
  # hook, whose callbacks see an empty $@; the transaction ends while perl
  # unwinds, where a destructor sees the exception it unwinds with
  it 'shows hooks run while a request unwinds its exception in $@' => sub {
    my %seen;
    my $seeing = sub ($name) {
      return sub ($event, $) {
        use warnings FATAL => 'uninitialized';
        $seen{$name} = "$@";
        return $event;
      };
    };
    Sentry::SDK->init({
      transport               => $transport,
      traces_sample_rate      => 1,
      before_send             => $seeing->('before_send'),
      before_send_transaction => $seeing->('before_send_transaction'),
    });
    my $error
      = eval { run_app('My::Plain', QUERY_STRING => 'rm=dies'); '' } // $@;

    is_deeply \%seen,
      { before_send => '', before_send_transaction => $error };
  };

  it 'captures exceptions while the application is created' => sub {
    my $error = eval { run_app('My::DyingSetup'); '' } // $@;

    is_deeply [$error,
      map { [$_->@{qw(type message mechanism)}] } summaries->@*],
      [
        "setup failed\n",
        ['event', 'setup failed', 'auto.http.cgi_application'],
      ];
  };

  it 'leaves the location of errors to the application' => sub {
    my $error
      = eval { run_app('My::Plain', QUERY_STRING => 'rm=missing'); '' } // $@;

    like $error,
      qr/No such run mode.* at \S*integration-cgi-application\.t line/;
  };

  it 'leaves the location of errors to subclasses calling run' => sub {
    local %ENV = (
      %ENV,
      CGI_APP_RETURN_ONLY => 1,
      REQUEST_METHOD      => 'GET',
      QUERY_STRING        => 'rm=missing'
    );
    CGI::initialize_globals();
    my $line  = __LINE__ + 1;
    my $error = eval { My::Plain->serve; '' } // $@;

    like $error,
      qr/No such run mode 'missing' at \Q@{[__FILE__]}\E line $line\.$/;
  };

  it 'answers whatever flushing STDOUT does' => sub {
    local %ENV = (%ENV, REQUEST_METHOD => 'GET');
    CGI::initialize_globals();
    my $response;
    capture_stderr {
      tie *STDOUT, 'Local::FailingFlush';
      $response = eval { My::Plain->new->run };
      untie *STDOUT;
    };

    is_deeply [$response =~ /(hello)\z/, map { $_->{type} } summaries->@*],
      ['hello', 'event', 'transaction'];
  };

  it 'leaves applications alone when it is not enabled' => sub {
    Sentry::SDK->init({
      transport            => $transport,
      traces_sample_rate   => 1,
      default_integrations => 0,
    });

    is_deeply [
      run_app('My::Plain') =~ /(hello)\z/,
      scalar payloads_sent($transport)->@*
      ],
      ['hello', 1];
  };
};

describe 'Sentry::Integration::CGIApplication as PSGI application' => sub {
  before each => sub {
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
    Sentry::Runtime->reset;
  };

  after each => sub { Sentry::Runtime->reset };

  # Without Plack::Middleware::SentrySDK
  my $serve = sub (%env) {
    my $app = My::Plain->psgi_app;
    capture_stderr {
      $app->({
        'psgi.version'    => [1, 1],
        'psgi.run_once'   => 0,
        'psgi.input'      => \*STDIN,
        'psgi.errors'     => \*STDERR,
        'psgi.url_scheme' => 'http',
        REQUEST_METHOD    => 'GET',
        SERVER_NAME       => 'example.com',
        SERVER_PORT       => 80,
        %env,
      });
    };
    return [Sentry::Runtime->server, Sentry::Transport::Queue->is_held];
  };

  it 'serves requests of a server, sending in its cleanup phase' => sub {
    return pass 'needs CGI::PSGI' if !$Has_cgi_psgi;
    my @cleanup;
    my $served
      = $serve->('psgix.cleanup' => 1, 'psgix.cleanup.handlers' => \@cleanup,);
    $_->({}) for @cleanup;

    is_deeply [$served, Sentry::Transport::Queue->is_held],
      [['psgi', !!1], !!0];
  };

  it 'sends at once without cleanup phase' => sub {
    return pass 'needs CGI::PSGI' if !$Has_cgi_psgi;
    is_deeply $serve->(), ['psgi', !!0];
  };

  it 'serves no requests of a server when run once' => sub {
    return pass 'needs CGI::PSGI' if !$Has_cgi_psgi;
    is_deeply $serve->('psgi.run_once' => 1), [undef, !!0];
  };
};

runtests;
