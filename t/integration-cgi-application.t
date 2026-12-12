use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception throw_frames throw_frame);
use Local::Spec;

use CGI;
use Fixture::CGIApplication         ();
use Local::Capture                  qw(capture stderr_of);
use Local::Recorded                 qw(discards sent_spans spans_of);
use Sentry::Internal::Client::Cores ();
use Sentry::Instrumentation;
use Sentry::Integration::CGIApplication;
use Sentry::Internal::Runtime;
use Sentry::SDK;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Queue;
use Sentry::Internal::Process ();

# A process of its own: no application here loads
# CGI::Application::Plugin::Sentry, as in applications that cannot be changed

my $transport;

my $Has_cgi_psgi = eval { require CGI::PSGI;                    1 };
my $Has_plack    = eval { require Plack::Middleware::SentrySDK; 1 };

{

  # Decides on the trace of a request once its run mode is known
  package My::Quiet;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('show');
    $self->run_modes([qw(show ping)]);
  }

  sub cgiapp_prerun ($self, $run_mode) {
    Sentry::SDK->ignore_current_request if $run_mode eq 'ping';
  }

  sub show ($self) {'show'}

  sub ping ($self) {
    Sentry::SDK->start_span({ name => 'list' })->end;
    return 'urls';
  }

  package My::Plain;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes([qw(hello dies captures throws errsv)]);
  }

  sub hello ($self) {
    Sentry::SDK->capture_message('hello');
    return 'hello';
  }

  sub dies ($self) { die "oops\n" }

  sub captures ($self) {
    eval { die "captured\n" };
    Sentry::SDK->capture_exception($@);
    die $@;
  }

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
  use Sentry::Internal::Base 'My::Plain';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes(hello => 'hello', AUTOLOAD => 'fallback');
  }

  sub fallback ($self, $rm) { return "no $rm" }
}

{

  # As authentication plugins send to a login page
  package My::Redirecting;
  use Sentry::Internal::Base 'My::Plain';

  sub cgiapp_prerun ($self, $rm) { $self->prerun_mode('hello') }
}

{

  # Registers run modes in prerun, as CGI::Application::Plugin::AutoRunmode
  # does
  package My::LateRunModes;
  use Sentry::Internal::Base 'My::Plain';

  sub setup ($self) { $self->run_modes([qw(hello)]) }

  sub cgiapp_prerun ($self, $rm) {
    $self->run_modes([$rm]) if $rm eq 'late';
  }

  sub late ($self) { return 'late' }
}

{

  # Run modes whose keys differ from the code they run
  package My::Keyed;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('show');
    $self->run_modes(
      show     => 'display_page',
      list     => sub ($self) {'list'},
      export   => \&csv,
      AUTOLOAD => 'not_found',
    );
  }

  sub csv ($self) {'a,b'}

  sub display_page ($self)      {'show'}
  sub not_found    ($self, $rm) {'not found'}
}

{

  # Dispatches by path with a table of its own, reporting the route
  package My::Routed;
  use Sentry::Internal::Base 'CGI::Application';
  use List::Util qw(pairs);

  my @routes = (
    qr{\A/articles/\d+\z} => ['/articles/:id', 'article'],
    qr{\A/?\z}            => ['/',             'home'],
  );

  sub setup ($self) {
    $self->start_mode('home');
    $self->run_modes([qw(home article)]);
  }

  sub cgiapp_prerun ($self, $rm) {
    my $query = $self->query;
    my ($route)
      = map { $_->value } grep { $query->path_info =~ $_->key } pairs @routes;
    return if !$route;
    Sentry::SDK->set_transaction_name(
      Sentry::SDK->http_transaction_name($query->request_method, $route->[0]),
      'route'
    );
    $self->prerun_mode($route->[1]);
  }

  sub home ($self) {'home'}

  sub article ($self) {
    Sentry::SDK->capture_message('article');
    return 'article';
  }
}

{

  # One run mode serves all content, named after the kind it loaded
  package My::FrontController;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('serve');
    $self->run_modes([qw(serve)]);
    $self->error_mode('error_page') if $self->query->param('error_page');
  }

  sub serve ($self) {
    my $query = $self->query;
    die "database down\n" if $query->param('fail_early');
    Sentry::SDK->set_transaction_name(Sentry::SDK->http_transaction_name(
      $query->request_method, 'My::Content::Article'
    ));
    die "article broken\n" if $query->param('fail');
    return 'article';
  }

  sub error_page ($self, $error) {
    $self->header_props(-status => 500);
    return 'error';
  }
}

{

  # Groups its requests by page, renaming them the ways an application can
  package My::Renaming;
  use Sentry::Internal::Base 'My::Plain';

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
      Sentry::SDK->get_current_span->root_span->set_name($name);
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
  use Sentry::Internal::Base 'CGI::Application';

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

  # Reads its configuration as it is created, as applications do in
  # cgiapp_init (e.g. from a database)
  package My::Configured;
  use Sentry::Internal::Base 'My::Plain';

  sub cgiapp_init ($self, @) {
    Sentry::Instrumentation->new->in_span({ description => 'configuration' },
      sub { });
  }
}

{

  package My::DyingSetup;
  use Sentry::Internal::Base 'My::Plain';

  sub setup ($self) { die "setup failed\n" }
}

{

  # Calls instrumented code after the SDK's teardown callback, which runs
  # before most others: in a callback of its own, in one of its class (e.g.
  # of plugins disconnecting from a database) and in teardown
  package My::TearingDown;
  use Sentry::Internal::Base 'My::Plain';
  use Sentry::Instrumentation ();

  __PACKAGE__->add_callback(teardown => sub ($self) { _query('class') });

  sub setup ($self) {
    $self->SUPER::setup;
    $self->add_callback(teardown => sub ($self) { _query('object') });
  }

  sub teardown ($self) {
    _query('teardown');
    die "teardown failed\n" if $self->query->param('fail');
  }

  sub _query ($description) {
    Sentry::Instrumentation->new->in_span(
      { op => 'db', description => $description },
      sub ($) {1});
  }
}

{

  # Runs another application in a run mode, e.g. to embed its page
  package My::Embedding;
  use Sentry::Internal::Base 'CGI::Application';
  use Sentry::Instrumentation ();

  sub setup ($self) {
    $self->start_mode('page');
    $self->run_modes([qw(page leaking creating)]);
  }

  # Without catching what the embedded one dies of
  sub leaking ($self) {
    return My::Embedded->new(PARAMS => { fail => 1 })->run;
  }

  sub creating ($self) {
    eval { My::DyingSetup->new };
    return 'created';
  }

  sub page ($self) {
    my $embedded = My::Embedded->new->run;
    eval { My::Embedded->new(PARAMS => { fail => 1 })->run };
    Sentry::Instrumentation->new->in_span(
      { op => 'db', description => 'after' },
      sub ($) {1});
    return "page: $embedded";
  }

  # Sets a header of its own, which the response of the page does not get
  package My::Embedded;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    # Not the run mode of the page
    $self->mode_param('part');
    $self->start_mode('part');
    $self->run_modes([qw(part)]);
  }

  sub part ($self) {
    die "part failed\n" if $self->param('fail');
    $self->header_props(-status => 404);
    Sentry::SDK->capture_message('part');
    return 'part';
  }
}

{

  # Runs itself once more in a run mode
  package My::Recursive;
  use Sentry::Internal::Base 'CGI::Application';
  use Sentry::Instrumentation ();

  sub setup ($self) {
    $self->start_mode('again');
    $self->run_modes([qw(again)]);
  }

  sub again ($self) {
    return 'inner' if $self->param('inner');
    $self->param(inner => 1);
    $self->header_props(-status => 404);
    my $inner = $self->run;
    Sentry::Instrumentation->new->in_span(
      { op => 'db', description => 'after' },
      sub ($) {1});
    return "outer: $inner";
  }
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

# The events and root spans (type root, attributes as plain values) sent,
# in this order
sub sent () {
  Sentry::Internal::Client::Cores->current->send_buffered('span');
  return [
    map {
          $_->type eq 'event' ? $_->payload
        : $_->type eq 'span' ? map { _root($_) }
        grep { $_->{is_segment} }
        $_->payload->{items}->@*
        : ()
    } map { $_->items->@* } $transport->envelopes->@*
  ];
}

sub _root ($span) {
  my $attributes = $span->{attributes};
  return {
    $span->%*,
    type       => 'root',
    attributes =>
      { map { ($_ => $attributes->{$_}{value}) } keys $attributes->%* },
  };
}

sub _is_root ($sent) { return ($sent->{type} // '') eq 'root' }

sub http_status_of ($sent) {
  return _is_root($sent)
    ? $sent->{attributes}{'http.response.status_code'}
    : undef;
}

# The spans sent, by name, with the name of their parent
sub spans () {
  Sentry::Internal::Client::Cores->current->send_buffered('span');
  my @spans = map { $_->payload->{items}->@* }
    grep { $_->type eq 'span' } map { $_->items->@* } $transport->envelopes->@*;
  my %name_of = map { ($_->{span_id} => $_->{name}) } @spans;
  return [
    sort { $a->{name} cmp $b->{name} } map { {
      name   => $_->{name},
      parent => defined $_->{parent_span_id}
      ? $name_of{ $_->{parent_span_id} } // '<unknown>'
      : undef
    } } @spans
  ];
}

sub _source ($sent) {
  return _is_root($sent)
    ? $sent->{attributes}{'sentry.segment.name.source'}
    : undef;
}

sub summaries () {
  return [
    map { {
      type      => $_->{type} // 'event',
      name      => _is_root($_) ? $_->{name} : $_->{transaction},
      message   => $_->{message} // thrown_exception($_)->{value},
      mechanism => thrown_exception($_)->{mechanism}{type},
      status    => _is_root($_) ? $_->{status} : undef,
    } } sent()->@*
  ];
}

# As [type, name, source of the name]
sub named () {
  return [
    map { [
      $_->{type} // 'event',
      _is_root($_) ? $_->{name} : $_->{transaction},
      _source($_)
    ] } sent()->@*
  ];
}

# How each event and root span names the run mode. Tags and contexts are
# the events' only.
sub run_modes () {
  return [map { _run_mode_of($_) } sent()->@*];
}

sub _run_mode_of ($sent) {
  my $root = _is_root($sent);
  my $tags = $sent->{tags};
  return {
    type        => $sent->{type} // 'event',
    transaction => $root ? $sent->{name} : $sent->{transaction},
    source      => _source($sent),
    tags        => $root
    ? undef
    : {
      map { exists $tags->{$_} ? ($_ => $tags->{$_}) : () }
        qw(runmode runmode.requested cgiapp.class)
    },
    cgiapp   => $root ? undef : $sent->{contexts}{cgiapp},
    function => $root ? $sent->{attributes}{'code.function.name'} : undef,
  };
}

# Only root spans carry the source of their name and the code the run mode
# ran, only events tags and the context
sub event_and_root (%named) {
  my $function = delete $named{function};
  return [
    { %named, source => undef, function => undef, type => 'event' },
    {
      %named,
      tags     => undef,
      cgiapp   => undef,
      function => $function,
      type     => 'root'
    }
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
          name      => 'GET My::Plain#hello',
          message   => 'hello',
          mechanism => undef,
          status    => undef,
        },
        {
          type      => 'root',
          name      => 'GET My::Plain#hello',
          message   => undef,
          mechanism => undef,
          status    => 'ok',
        },
      ];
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
    run_app(
      'My::Plain',
      SCRIPT_NAME  => '/app.cgi',
      QUERY_STRING => 'rm=hello',
      HTTP_X_PROBE => 'health'
    );

    is_deeply \@requests,
      [{
        'url.full'                    => 'http://example.com/app.cgi',
        'url.path'                    => '/app.cgi',
        'url.scheme'                  => 'http',
        'url.query'                   => 'rm=hello',
        'http.request.method'         => 'GET',
        'http.request.header.host'    => ['example.com'],
        'http.request.header.x-probe' => ['health'],
      }];
  };

  it 'drops requests the application ignores once their run mode is known' =>
    sub {
      run_app('My::Quiet', QUERY_STRING => "rm=$_") for qw(ping show);

      is_deeply [summaries(), $transport->discarded_events],
      [
        [{
          type      => 'root',
          name      => 'GET My::Quiet#show',
          message   => undef,
          mechanism => undef,
          status    => 'ok',
        }],
        [{ reason => 'ignored', category => 'span', quantity => 2 }]
      ];
    };

  describe 'names requests after the run mode that runs' => sub {
    it 'the one prerun chose, keeping the one asked for' => sub {
      run_app('My::Redirecting', QUERY_STRING => 'rm=dies');

      is_deeply run_modes,
        event_and_root(
          transaction => 'GET My::Redirecting#hello',
          source      => 'component',
          tags        => {
            runmode             => 'hello',
            'runmode.requested' => 'dies',
            'cgiapp.class'      => 'My::Redirecting',
          },
          cgiapp   => { requested_run_mode => 'dies' },
          function => 'My::Plain::hello',
        );
    };

    it 'the one asked for if prerun chose it, too' => sub {
      run_app('My::Redirecting', QUERY_STRING => 'rm=hello');

      is_deeply run_modes,
        event_and_root(
          transaction => 'GET My::Redirecting#hello',
          source      => 'component',
          tags   => { runmode => 'hello', 'cgiapp.class' => 'My::Redirecting' },
          cgiapp => undef,
          function => 'My::Plain::hello',
        );
    };

    it 'the one prerun chose, no tag for one the application lacks' => sub {
      run_app('My::Redirecting', QUERY_STRING => 'rm=x1234');

      is_deeply run_modes,
        event_and_root(
          transaction => 'GET My::Redirecting#hello',
          source      => 'component',
          tags   => { runmode => 'hello', 'cgiapp.class' => 'My::Redirecting' },
          cgiapp => { requested_run_mode => 'x1234' },
          function => 'My::Plain::hello',
        );
    };

    it 'one prerun registered' => sub {
      my $response = run_app('My::LateRunModes', QUERY_STRING => 'rm=late');

      is_deeply [$response =~ /(late)\z/, run_modes->@*],
        [
          'late',
          {
            type        => 'root',
            transaction => 'GET My::LateRunModes#late',
            source      => 'component',
            tags        => undef,
            cgiapp      => undef,
            function    => 'My::LateRunModes::late',
          },
        ];
    };

    # The run mode parameter is user input: scanners and typos must not make
    # a name or tag of their own
    it 'AUTOLOAD for a run mode the application lacks' => sub {
      my $response = run_app('My::Autoloading', QUERY_STRING => 'rm=x1234');
      run_app('My::Autoloading', QUERY_STRING => 'rm=hello');

      is_deeply [$response =~ /(no x1234)\z/, run_modes->@*],
        [
          'no x1234',
          {
            type        => 'root',
            transaction => 'GET My::Autoloading#AUTOLOAD',
            source      => 'component',
            tags        => undef,
            cgiapp      => undef,
            function    => 'My::Autoloading::fallback',
          },
          event_and_root(
            transaction => 'GET My::Autoloading#hello',
            source      => 'component',
            tags => { runmode => 'hello', 'cgiapp.class' => 'My::Autoloading' },
            cgiapp   => undef,
            function => 'My::Plain::hello',
          )->@*,
        ];
    };

    it 'a fixed one for a run mode nothing serves' => sub {
      eval { run_app('My::Plain', QUERY_STRING => 'rm=x1234'); 1 }
        and fail 'run must die';

      is_deeply run_modes,
        event_and_root(
          transaction => 'GET My::Plain#<unknown>',
          source      => 'component',
          tags   => { runmode => '<unknown>', 'cgiapp.class' => 'My::Plain' },
          cgiapp => { requested_run_mode => 'x1234' },
        );
    };
  };

  # Without CGI::Application::Dispatch the server answers the exception
  it 'reports a run mode nothing serves as error of the request' => sub {
    eval { run_app('My::Plain', QUERY_STRING => 'rm=x1234'); 1 }
      and fail 'run must die';

    is_deeply [map { [$_->@{qw(type mechanism status)}] } summaries->@*],
      [['event', 'auto.http.cgi_application', undef], ['root', undef, 'error'],
      ];
  };

  # Sentry groups frames by function: all would look alike
  it 'names anonymous run modes after them' => sub {
    for my $mode (qw(start other later)) {
      eval { run_app('My::Callbacks', QUERY_STRING => "rm=$mode"); 1 }
        and fail 'run must die';
    }

    is_deeply [map { throw_frame($_)->{function} }
      grep { !$_->{type} } sent()->@*],
      [
        'My::Callbacks::start (run mode)',
        'My::Callbacks::other (run mode)',
        'My::Callbacks::also (run mode)',
      ];
  };

  describe 'names requests after the run mode key' => sub {
    it 'with the HTTP method, whatever code it runs' => sub {
      run_app('My::Keyed', QUERY_STRING => "rm=$_") for qw(show list nope);
      run_app('My::Keyed', QUERY_STRING => 'rm=show', REQUEST_METHOD => $_)
        for qw(post FOO);

      is_deeply named,
        [
          map { ['root', $_, 'component'] } 'GET My::Keyed#show',
          'GET My::Keyed#list',
          'GET My::Keyed#AUTOLOAD',
          'POST My::Keyed#show',
          '_OTHER My::Keyed#show',
        ];
    };

   # Spec: https://develop.sentry.dev/sdk/telemetry/spans/#attribute-conventions
   # (code.function.name); anonymous ones by the run mode, also once the
   # SDK named them for their frames
    it 'with the code it ran as code.function.name' => sub {
      run_app('My::Keyed', QUERY_STRING => "rm=$_")
        for qw(show list list export nope);

      is_deeply [map { $_->{attributes}{'code.function.name'} }
        grep { _is_root($_) } sent()->@*],
        [
        qw(My::Keyed::display_page My::Keyed::list My::Keyed::list My::Keyed::csv My::Keyed::not_found)
        ];
    };
  };

  describe 'requests the application routed' => sub {
    it 'are named after the route, whatever run mode prerun chose' => sub {
      run_app('My::Routed', PATH_INFO => '/articles/42');

      is_deeply named,
        [
          ['event', 'GET /articles/:id', undef],
          ['root',  'GET /articles/:id', 'route'],
        ];
    };

    it 'are named as the integrations name requests' => sub {
      run_app(
        'My::Routed',
        PATH_INFO      => '/articles/42',
        REQUEST_METHOD => $_
      ) for qw(FOO post);

      is_deeply [map { $_->[1] } named->@*],
        [('_OTHER /articles/:id') x 2, ('POST /articles/:id') x 2];
    };

    it 'are named after the run mode without a route' => sub {
      run_app('My::Routed', PATH_INFO => '/nowhere');

      is_deeply named, [['root', 'GET My::Routed#home', 'component']];
    };
  };

  # Owner of the routes: the application's own table, known before the
  # run mode runs. The sampler and ignore_spans see the route the request
  # is named after.
  describe 'requests a route resolver names' => sub {
    my @sampled;
    my $init = sub ($route) {
      @sampled = ();
      Sentry::SDK->init({
        transport    => $transport,
        integrations =>
          [Sentry::Integration::CGIApplication->new(route => $route)],
        traces_sampler => sub ($context) {
          push @sampled,
            [$context->{transaction_context}->@{qw(name source)}];
          return 1;
        },
      });
    };

    it 'are named after the route from the start' => sub {
      $init->(sub ($app) {
        return $app->query->path_info =~ m{\A/articles/}
          ? '/articles/:id'
          : undef;
      });
      run_app('My::Plain', PATH_INFO => '/articles/42');
      run_app('My::Plain', PATH_INFO => '/nowhere');

      is_deeply [\@sampled, named],
        [
          [
            ['GET /articles/:id', 'route'], ['GET My::Plain#hello', 'component']
          ],
          [
            ['event', 'GET /articles/:id',   undef],
            ['root',  'GET /articles/:id',   'route'],
            ['event', 'GET My::Plain#hello', undef],
            ['root',  'GET My::Plain#hello', 'component'],
          ]
        ];
    };

    it 'need a resolver that is code' => sub {
      is dies { Sentry::Integration::CGIApplication->new(route => '/x') },
        "The route of Sentry::Integration::CGIApplication is no code reference\n";
    };

    it 'are named after the run mode if it dies, with an error logged' =>
      sub {
        $init->(sub ($app) {
          die "no table\n";
        });
        local %ENV = (
          %ENV,
          CGI_APP_RETURN_ONLY => 1,
          HTTP_HOST           => 'example.com',
          REQUEST_METHOD      => 'GET',
        );
        CGI::initialize_globals();
        my (undef, $stderr) = capture { My::Plain->new->run };

        is_deeply [\@sampled, !!($stderr =~ /route resolver failed: no table/)],
        [[['GET My::Plain#hello', 'component']], !!1];
      };

    it 'give the root span the route as http.route' => sub {
      $init->(sub ($app) {'/articles/:id'});
      run_app('My::Plain', PATH_INFO => '/articles/42');

      is_deeply [
        map { [
          $_->{name},
          $_->{attributes}->@{qw(sentry.segment.name.source http.route)}
        ] } grep { _is_root($_) } sent()->@*
        ],
        [['GET /articles/:id', 'route', '/articles/:id']];
    };

    # Tables of applications routing by regex: compiled, interpolated into
    # strings, or keys of a hash (stringified)
    my $page = qr{(?:/\d)?};
    it_each 'are named after the pattern of a regex route, %s' => [
      ['as qr',                      qr{^$page/file/fetch/(name=.+)$}],
      ['interpolated into a string', "^$page/file/fetch/(name=.+)\$"],
      ['stringified',                "" . qr{^$page/file/fetch/(name=.+)$}],
    ] => sub ($, $route) {
      $init->(sub ($app) {$route});
      run_app('My::Plain', PATH_INFO => '/1/file/fetch/name=a.pdf');

      is_deeply [
        map { [
          $_->{name},
          $_->{attributes}->@{qw(sentry.segment.name.source http.route)}
        ] } grep { _is_root($_) } sent()->@*
        ],
        [[
          'GET (?:(?:/\d)?)/file/fetch/(name=.+)', 'route',
          '(?:(?:/\d)?)/file/fetch/(name=.+)'
        ]];
    };

    it 'keep alternations and escaped anchors of regex routes' => sub {
      $init->(sub ($app) {qr{\A/(?:news|blog)/(\d+)\.html\$?|/feed\$\z}});
      run_app('My::Plain', PATH_INFO => '/news/1.html');

      is_deeply [map { $_->[1] } grep { $_->[0] eq 'root' } named()->@*],
        ['GET /(?:news|blog)/(\d+)\.html\$?|/feed\$'];
    };
  };

  describe 'front controllers naming requests at run time' => sub {
    my $served = sub (%params) {
      my $query = join '&', map {"$_=$params{$_}"} sort keys %params;
      eval { run_app('My::FrontController', QUERY_STRING => $query); 1 };
      return named;
    };

    it 'keep the name' => sub {
      is_deeply $served->(), [['root', 'GET My::Content::Article', 'custom']];
    };

    it 'keep the name when the run mode dies' => sub {
      is_deeply $served->(fail => 1),
        [
          ['event', 'GET My::Content::Article', undef],
          ['root',  'GET My::Content::Article', 'custom'],
        ];
    };

    it 'keep the name when error_mode answers' => sub {
      is_deeply $served->(fail => 1, error_page => 1),
        [
          ['event', 'GET My::Content::Article', undef],
          ['root',  'GET My::Content::Article', 'custom'],
        ];
    };

    it 'keep the run mode for errors before the name is set' => sub {
      is_deeply $served->(fail_early => 1),
        [
          ['event', 'GET My::FrontController#serve', undef],
          ['root',  'GET My::FrontController#serve', 'component'],
        ];
    };
  };

  describe 'requests the application renamed' => sub {
    for my $via (qw(configure_scope current_scope sdk span)) {
      it "carry the name, set with $via" => sub {
        run_app('My::Renaming', QUERY_STRING => "via=$via");

        is_deeply named,
          [
            ['event', 'GET My::Page', undef],
            ['root',  'GET My::Page', 'custom'],
          ];
      };
    }

    it 'keep the name the application gave before the run mode' => sub {
      run_app('My::Renaming',
        QUERY_STRING => 'via=configure_scope&in_prerun=1');

      is_deeply named,
        [['event', 'GET My::Page', undef], ['root', 'GET My::Page', 'custom'],];
    };

    it 'carry the name to the error of the request' => sub {
      eval {
        run_app('My::Renaming',
          QUERY_STRING => 'rm=dies&via=configure_scope');
        1;
      } and fail 'run must die';

      is_deeply named,
        [['event', 'GET My::Page', undef], ['root', 'GET My::Page', 'custom'],];
    };

    it 'are named after the run mode otherwise' => sub {
      run_app('My::Renaming');

      is_deeply named,
        [
          ['event', 'GET My::Renaming#page', undef],
          ['root',  'GET My::Renaming#page', 'component'],
        ];
    };
  };

  describe 'teardown after the callback of the integration' => sub {
    it 'is part of the span of the request' => sub {
      run_app('My::TearingDown');

      is_deeply spans(),
        [
          { name => 'GET My::TearingDown#hello', parent => undef },
          { name => 'class',    parent => 'GET My::TearingDown#hello' },
          { name => 'object',   parent => 'GET My::TearingDown#hello' },
          { name => 'teardown', parent => 'GET My::TearingDown#hello' },
        ];
    };

    it 'has a parent span in requests not sampled' => sub {
      Sentry::SDK->init({ transport => $transport, traces_sample_rate => 0 });
      run_app('My::TearingDown');

      # The root span and the three of teardown
      is_deeply $transport->discarded_events,
        [{ reason => 'sample_rate', category => 'span', quantity => 4 }];
    };

    it 'fails the request when it dies' => sub {
      eval { run_app('My::TearingDown', QUERY_STRING => 'fail=1'); 1 }
        and fail 'run must die';

      is_deeply summaries,
        [
          {
            type      => 'event',
            name      => 'GET My::TearingDown#hello',
            message   => 'hello',
            mechanism => undef,
            status    => undef,
          },
          {
            type      => 'event',
            name      => 'GET My::TearingDown#hello',
            message   => 'teardown failed',
            mechanism => 'auto.http.cgi_application',
            status    => undef,
          },
          {
            type      => 'root',
            name      => 'GET My::TearingDown#hello',
            message   => undef,
            mechanism => undef,
            status    => 'error',
          },
        ];
    };

    it 'keeps the status of the response printed when it dies' => sub {
      eval {
        run_app(
          'My::TearingDown',
          QUERY_STRING        => 'fail=1',
          CGI_APP_RETURN_ONLY => 0
        );
        1;
      } and fail 'run must die';

      is_deeply [
        map { [$_->{type} // 'event', http_status_of($_), $_->{status}] }
          sent()->@*
        ],
        [
          ['event', undef, undef],
          ['event', undef, undef],
          ['root',  200,   'error']
        ];
    };
  };

  describe 'an application run in a run mode' => sub {
    it 'is part of the request of the one running it' => sub {
      run_app('My::Embedding');

      is_deeply [run_modes(), spans()],
        [
          [
            {
              type        => 'event',
              transaction => 'GET My::Embedding#page',
              source      => undef,
              tags => { runmode => 'page', 'cgiapp.class' => 'My::Embedding' },
              cgiapp   => undef,
              function => undef,
            },
            {
              type        => 'event',
              transaction => 'GET My::Embedding#page',
              source      => undef,
              tags => { runmode => 'page', 'cgiapp.class' => 'My::Embedding' },
              cgiapp   => undef,
              function => undef,
            },
            {
              type        => 'root',
              transaction => 'GET My::Embedding#page',
              source      => 'component',
              tags        => undef,
              cgiapp      => undef,
              function    => 'My::Embedding::page',
            },
          ],
          [
            { name => 'GET My::Embedding#page', parent => undef },
            { name => 'after', parent => 'GET My::Embedding#page' },
          ]
        ];
    };

    it 'reports its errors, not failing the request' => sub {
      run_app('My::Embedding');

      is_deeply [map { [$_->@{qw(type message mechanism status)}] }
          summaries->@*],
        [
          ['event', 'part',        undef,                       undef],
          ['event', 'part failed', 'auto.http.cgi_application', undef],
          ['root',  undef,         undef,                       'ok'],
        ];
    };

    it 'fails the request with what it dies of, reported once' => sub {
      eval { run_app('My::Embedding', QUERY_STRING => 'rm=leaking'); 1 }
        and fail 'run must die';

      is_deeply [map { [$_->@{qw(type message mechanism status)}] }
          summaries->@*],
        [
          ['event', 'part failed', 'auto.http.cgi_application', undef],
          ['root',  undef,         undef,                       'error'],
        ];
    };

    it 'fails the request only if it fails while created' => sub {
      run_app('My::Embedding', QUERY_STRING => 'rm=creating');

      is_deeply [map { [$_->@{qw(type message mechanism status)}] }
          summaries->@*],
        [
          ['event', 'setup failed', 'auto.http.cgi_application', undef],
          ['root',  undef,          undef,                       'ok'],
        ];
    };

    it 'is part of the request of the same object running it' => sub {
      my $response = run_app('My::Recursive');

      is_deeply [
        $response =~ /(outer: .*)\z/s,
        [map { [http_status_of($_), $_->{status}] } sent()->@*], spans()
        ],
        [
          "outer: Status: 404\r\nContent-Type: text/html; charset=ISO-8859-1\r\n\r\ninner",
          [[404, 'error']],
          [
            { name => 'GET My::Recursive#again', parent => undef },
            { name => 'after', parent => 'GET My::Recursive#again' },
          ]
        ];
    };
  };

  it 'reports where an object without a stack trace was thrown' => sub {
    eval { run_app('My::Plain', QUERY_STRING => 'rm=throws'); 1 }
      and fail 'run must die';

    my ($event) = grep { $_->{exception} } sent()->@*;
    my @frames = throw_frames($event)->@*;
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
      [['event', 'auto.http.cgi_application', undef], ['root', undef, 'error'],
      ];
  };

  it 'does not capture again what the run mode captured' => sub {
    eval { run_app('My::Plain', QUERY_STRING => 'rm=captures'); 1 }
      and fail 'run must die';

    is_deeply [map { [$_->@{qw(type mechanism status)}] } summaries->@*],
      [['event', 'generic', undef], ['root', undef, 'error']];
  };

  # As without the SDK: the error is captured in CGI::Application's error
  # hook, whose callbacks see an empty $@; the span ends while perl unwinds,
  # where a destructor sees the exception it unwinds with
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
      transport          => $transport,
      traces_sample_rate => 1,
      before_send        => $seeing->('before_send'),
      before_send_span   => $seeing->('before_send_span'),
    });
    my $error
      = eval { run_app('My::Plain', QUERY_STRING => 'rm=dies'); '' } // $@;

    is_deeply \%seen, { before_send => '', before_send_span => $error };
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
    my $error
      = eval { Fixture::CGIApplication::serve('My::Plain'); '' } // $@;

    like $error,
      qr/No such run mode 'missing' at \Q$INC{'Fixture\/CGIApplication.pm'}\E line 10\.$/;
  };

  it 'answers whatever flushing STDOUT does' => sub {
    local %ENV = (%ENV, REQUEST_METHOD => 'GET');
    CGI::initialize_globals();
    my $response;
    stderr_of {
      tie *STDOUT, 'Local::FailingFlush';
      $response = eval { My::Plain->new->run };
      untie *STDOUT;
    };

    is_deeply [$response =~ /(hello)\z/, map { $_->{type} } summaries->@*],
      ['hello', 'event', 'root'];
  };

  it 'leaves applications alone when it is not enabled' => sub {
    Sentry::SDK->init({
      transport            => $transport,
      traces_sample_rate   => 1,
      default_integrations => 0,
    });

    is_deeply [run_app('My::Plain') =~ /(hello)\z/, scalar sent()->@*],
      ['hello', 1];
  };
};

describe 'Sentry::Integration::CGIApplication as PSGI application' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
  };

  after each => sub { Sentry::Internal::Process->reset_for_tests };

  my $call = sub ($app, %env) {
    my (undef, undef, $response) = capture {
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
    return $response;
  };

  # As a server does once it has written the response
  my $close = sub ($response) {
    my $body = $response->[2];
    return if ref $body eq 'ARRAY';
    1 while defined $body->getline;
    $body->close;
  };

  # A PSGI application of its own, without Plack::Middleware::SentrySDK
  my $serve = sub (%env) {
    $close->($call->(
      sub ($env) {
        My::Plain->new(QUERY => CGI::PSGI->new($env))->run_as_psgi;
      },
      %env
    ));
    return [
      Sentry::Internal::Runtime->server,
      Sentry::Internal::Transport::Queue->is_held
    ];
  };

  it 'serves requests of a server, sending in its cleanup phase' => sub {
    return pass 'needs CGI::PSGI' if !$Has_cgi_psgi;
    my @cleanup;
    my $served
      = $serve->('psgix.cleanup' => 1, 'psgix.cleanup.handlers' => \@cleanup,);
    $_->({}) for @cleanup;

    is_deeply [$served, Sentry::Internal::Transport::Queue->is_held],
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

  # psgi_app creates the object per request: what cgiapp_init and setup
  # call belongs to the request, as under a server integration
  describe 'of psgi_app' => sub {
    it 'traces what the application calls as it is created' => sub {
      return pass 'needs CGI::PSGI and Plack'
        if !$Has_cgi_psgi || !$Has_plack;
      $close->($call->(My::Configured->psgi_app));
      my ($root) = grep { $_->{is_segment} } sent_spans->@*;

      is_deeply [$root->{name}, spans_of($root), discards],
        [
          'GET My::Configured#hello',
          [[undef, 'configuration', 'ok', 'auto', 'root']], []
        ];
    };

    it 'sends once the server has written the response' => sub {
      return pass 'needs CGI::PSGI and Plack'
        if !$Has_cgi_psgi || !$Has_plack;
      my $response = $call->(My::Plain->psgi_app);
      my $held     = Sentry::Internal::Transport::Queue->is_held;
      $close->($response);

      is_deeply [$held, Sentry::Internal::Transport::Queue->is_held],
        [!!1, !!0];
    };

    it 'fails the request of an application failing to be created' => sub {
      return pass 'needs CGI::PSGI and Plack'
        if !$Has_cgi_psgi || !$Has_plack;
      my $app   = My::DyingSetup->psgi_app;
      my $error = eval { $call->($app); '' } // $@;

      is_deeply [
        $error,
        map { [$_->@{qw(type message mechanism status)}] } summaries->@*
        ],
        [
          "setup failed\n",
          ['event', 'setup failed', 'auto.http.cgi_application', undef],
          ['root',  undef,          undef,                       'error'],
        ];
    };

    it 'is left as it is while the integration is not enabled' => sub {
      return pass 'needs CGI::PSGI and Plack'
        if !$Has_cgi_psgi || !$Has_plack;
      my $app = My::Configured->psgi_app;
      Sentry::SDK->init({
        transport            => $transport,
        traces_sample_rate   => 1,
        default_integrations => 0,
      });
      $close->($call->($app));

      is_deeply [sent_spans(), discards],
        [[], [['no_parent_span', 'span', 1]]];
    };
  };
};

runtests;
