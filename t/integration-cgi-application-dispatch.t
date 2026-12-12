use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require CGI::Application::Dispatch; 1 }
    or Test::More::plan(skip_all => 'CGI::Application::Dispatch not installed');
}

use CGI;
use CGI::Application::Dispatch::Regexp;
use Local::Capture                  qw(capture);
use Local::Recorded                 qw(discards sent_spans spans_of);
use Sentry::Internal::Client::Cores ();
use Sentry::Instrumentation;
use Sentry::SDK;
use Sentry::Transport::Memory;

my $Has_psgi
  = eval { require CGI::Application::Dispatch::PSGI; require CGI::PSGI; 1 };
my $Has_plack = eval { require Plack::Middleware::SentrySDK; 1 };

{

  package My::Shop;
  use Sentry::Internal::Base 'CGI::Application';

  BEGIN { $INC{'My/Shop.pm'} = __FILE__ }

  sub setup ($self) {
    $self->start_mode('list');
    $self->run_modes(list => 'list', show => 'show_item', login => 'login');
  }

  sub cgiapp_prerun ($self, $rm) {
    my $query = $self->query;
    $self->prerun_mode('login') if $query->param('logged_out');
    $self->prerun_mode('lgoin') if $query->param('typo');
  }

  sub list ($self) {'list'}

  sub show_item ($self) {
    Sentry::SDK->capture_message('shown');
    return 'shown';
  }

  sub login ($self) {'login'}
}

{

  # Reads its configuration as it is created
  package My::Configured;
  use Sentry::Internal::Base 'CGI::Application';

  BEGIN { $INC{'My/Configured.pm'} = __FILE__ }

  sub cgiapp_init ($self, @) {
    Sentry::Instrumentation->new->in_span({ description => 'configuration' },
      sub { });
  }

  sub setup ($self) {
    $self->start_mode('show');
    $self->run_modes([qw(show)]);
  }

  sub show ($self) {'shown'}
}

{

  # Starts with a run mode it lacks
  package My::Broken;
  use Sentry::Internal::Base 'CGI::Application';

  BEGIN { $INC{'My/Broken.pm'} = __FILE__ }

  sub setup ($self) {
    $self->start_mode('strat');
    $self->run_modes([qw(start)]);
  }

  sub start ($self) {'start'}
}

{

  # A rule syntax of its own
  package My::OwnDispatch;
  use Sentry::Internal::Base 'CGI::Application::Dispatch';

  sub _parse_path ($self, $path, $table) {
    return $path eq '/shop/' ? { app => 'Shop', rm => 'show' } : undef;
  }
}

{

  # Prepares the path for the inherited rules
  package My::LowercaseDispatch;
  use Sentry::Internal::Base 'CGI::Application::Dispatch';

  sub _parse_path ($self, $path, @rest) {
    return $self->SUPER::_parse_path(lc $path, @rest);
  }
}

{

  # Dispatches in a run mode, e.g. to embed the page of another application
  package My::Portal;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('portal');
    $self->run_modes([qw(portal)]);
  }

  sub portal ($self) {
    my $embedded = CGI::Application::Dispatch->dispatch(
      prefix => 'My',
      table  => [':app/:rm' => {}]
    );
    return "portal: $embedded";
  }
}

{

  # Runs another application in a run mode, which no dispatcher runs
  package My::Frame;
  use Sentry::Internal::Base 'CGI::Application';

  BEGIN { $INC{'My/Frame.pm'} = __FILE__ }

  sub setup ($self) {
    $self->mode_param('frame');
    $self->start_mode('frame');
    $self->run_modes([qw(frame)]);
  }

  sub frame ($self) {
    eval { My::Shop->new->run };
    return 'frame';
  }
}

my $transport;

my @table = (
  'order[post]'  => { app => 'shop', rm => 'show' },
  '/pay[post]'   => { app => 'shop', rm => 'show' },
  ':app/:rm/:id' => {},
  ':app/:rm'     => {},
  ':app'         => {},
);

sub dispatch ($class, $path, %env) {
  my $table = delete $env{table} // \@table;
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST           => 'example.com',
    REQUEST_METHOD      => 'GET',
    PATH_INFO           => $path,
    %env,
  );
  CGI::initialize_globals();
  my ($out, $err, $response)
    = capture { $class->dispatch(prefix => 'My', table => $table) };
  return $response;
}

# Events and root spans in the order they were sent, as
# [type, name, source, status]: root spans of the requests have type "root"
sub sent () {
  Sentry::Internal::Client::Cores->current->send_buffered('span');
  my @sent;
  for my $item (map { $_->items->@* } $transport->envelopes->@*) {
    my $payload = $item->payload;
    if ($item->type eq 'event') {
      push @sent, ['event', $payload->{transaction}, undef, undef];
    } elsif ($item->type eq 'span') {
      push @sent, map { [
        'root',                                                $_->{name},
        $_->{attributes}{'sentry.segment.name.source'}{value}, $_->{status}
      ] } grep { $_->{is_segment} } $payload->{items}->@*;
    }
  }
  return \@sent;
}

sub named () {
  return [map { [$_->@[0 .. 2]] } sent()->@*];
}

describe 'CGI::Application::Dispatch' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
  };

  it 'names requests after the rule that matched' => sub {
    my $response = dispatch('CGI::Application::Dispatch', '/shop/show/42');

    is_deeply [$response =~ /(shown)\z/, named->@*],
      [
        'shown',
        ['event', 'GET /:app/:rm/:id', undef],
        ['root',  'GET /:app/:rm/:id', 'route'],
      ];
  };

  it 'gives the root span the rule as http.route' => sub {
    dispatch('CGI::Application::Dispatch', '/shop/show/42');
    Sentry::Internal::Client::Cores->current->send_buffered('span');

    is_deeply [
      map {
        my $attributes = $_->{attributes};
        [
          $_->{name},
          map { $attributes->{$_}{value} }
            qw(sentry.segment.name.source http.route)
        ]
      } grep { $_->{is_segment} }
      map  { $_->payload->{items}->@* }
      grep { $_->type eq 'span' }
      map  { $_->items->@* } $transport->envelopes->@*
      ],
      [['GET /:app/:rm/:id', 'route', '/:app/:rm/:id']];
  };

  it 'leaves out the HTTP method a rule is restricted to' => sub {
    dispatch('CGI::Application::Dispatch', $_, REQUEST_METHOD => 'POST')
      for qw(/order /pay);

    is_deeply [map { $_->[1] } named->@*],
      ['POST /order', 'POST /order', 'POST /pay', 'POST /pay'];
  };

  it 'answers a run mode nothing serves as not found, captures no error' =>
    sub {
      my $response;
      my $warnings = warnings_of {
        $response = dispatch('CGI::Application::Dispatch', '/shop/nope/42')
      };

      is_deeply [
        $response =~ /\A(Status: 404)/,
        map { [$_->[0], $_->[3]] } sent()->@*
      ],
      ['Status: 404', ['root', 'error']];
      is_deeply $warnings, ["[Dispatch] ERROR: RM 'nope' not found\n"];
    };

  # Dispatch answers 404, but the client asked for nothing wrong
  it 'reports run modes the application chose and lacks as errors' => sub {
    my $warnings = warnings_of {
      dispatch('CGI::Application::Dispatch', '/shop/show/42',
        QUERY_STRING => 'typo=1');
      dispatch('CGI::Application::Dispatch', '/broken');
    };

    is_deeply [map { [$_->[0], $_->[3]] } sent()->@*],
      [['event', undef], ['root', 'error'], ['event', undef],
        ['root', 'error']];

    # Its own log, without what perl warns about its code (versions differ)
    is_deeply [grep {/\A\[Dispatch\]/} @$warnings],
      [
        "[Dispatch] ERROR: RM 'show' not found\n",
        "[Dispatch] ERROR: RM '' not found\n",
      ];
  };

  it 'leaves a request dispatching in a run mode to its application' => sub {
    my $warnings = warnings_of {
      local %ENV = (
        %ENV,
        CGI_APP_RETURN_ONLY => 1,
        REQUEST_METHOD      => 'GET',
        PATH_INFO           => '/shop/nope'
      );
      CGI::initialize_globals();
      capture { My::Portal->new->run };
    };

    is_deeply [sent(), $warnings],
      [
        [['root', 'GET My::Portal#portal', 'component', 'ok']],
        ["[Dispatch] ERROR: RM 'nope' not found\n"]
      ];
  };

  it 'reports run modes an application run in a run mode lacks as errors' =>
    sub {
      dispatch('CGI::Application::Dispatch', '/frame',
        QUERY_STRING => 'rm=nope');

      is_deeply sent(),
      [
        ['event', 'GET /:app', undef,   undef],
        ['root',  'GET /:app', 'route', 'ok']
      ];
    };

  it 'keeps the route when prerun chooses another run mode' => sub {
    dispatch('CGI::Application::Dispatch', '/shop/show/42',
      QUERY_STRING => 'logged_out=1');

    is_deeply named, [['root', 'GET /:app/:rm/:id', 'route']];
  };

  it 'leaves later requests to their run mode' => sub {
    dispatch('CGI::Application::Dispatch', '/shop/show/42');
    local %ENV = (%ENV, CGI_APP_RETURN_ONLY => 1, REQUEST_METHOD => 'GET');
    CGI::initialize_globals();
    capture { My::Shop->new->run };

    is_deeply named,
      [
        ['event', 'GET /:app/:rm/:id', undef],
        ['root',  'GET /:app/:rm/:id', 'route'],
        ['root',  'GET My::Shop#list', 'component'],
      ];
  };

  # The rule matched, but its application could not be loaded
  it 'leaves the route of a failed dispatch to nobody' => sub {
    my $warnings = warnings_of {
      dispatch('CGI::Application::Dispatch', '/missing/show');
    };
    dispatch('My::OwnDispatch', '/shop');

    is_deeply named,
      [
        ['event', 'GET My::Shop#show', undef],
        ['root',  'GET My::Shop#show', 'component'],
      ];
    is_deeply $warnings,
      ["[Dispatch] ERROR: Can't find module My::Missing\n"];
  };

  it 'names the requests of subclasses calling the inherited rules' => sub {
    dispatch('My::LowercaseDispatch', '/SHOP/show/42');

    is_deeply [map { $_->[1] } named->@*],
      ['GET /:app/:rm/:id', 'GET /:app/:rm/:id'];
  };

  it 'names qr rules of CGI::Application::Dispatch::Regexp by pattern' =>
    sub {
      dispatch('CGI::Application::Dispatch::Regexp',
        '/shop/42',
        table => [qr{/shop/(\d+)/?} => { app => 'Shop', rm => 'show' }]);

      is_deeply [map { $_->[1] } named->@*],
      ['GET /shop/(\d+)/?', 'GET /shop/(\d+)/?'];
    };

  # Dispatch::Regexp anchors rules itself; perl writes qr// interpolated
  # into a rule with its flags
  it 'names qr rules without anchors and the flags of embedded qr' => sub {
    my $page   = qr{(?:/\d+)?};
    my $format = qr{(xml|json)}i;
    dispatch('CGI::Application::Dispatch::Regexp', '/shop/42/1.json',
      table =>
        [qr{^/shop/(\d+)$page\.$format/?$} => { app => 'Shop', rm => 'show' }]);

    is_deeply [map { $_->[1] } named->@*],
      [('GET /shop/(\d+)(?:(?:/\d+)?)\.(?:(xml|json))/?') x 2];
  };

  it 'names rules as written without anchors' => sub {
    dispatch('CGI::Application::Dispatch::Regexp',
      '/shop/42',
      table => ['\A/shop/(\d+)/?\z' => { app => 'Shop', rm => 'show' }]);
    dispatch('CGI::Application::Dispatch::Regexp', '/shop/42',
      table => ['^/shop/(\d+)/?|/never\$' => { app => 'Shop', rm => 'show' }]
    );

    is_deeply [map { $_->[1] } named->@*],
      [('GET /shop/(\d+)/?') x 2, ('GET /shop/(\d+)/?|/never\$') x 2];
  };

  it 'names the rules of CGI::Application::Dispatch::Regexp as written' =>
    sub {
      dispatch('CGI::Application::Dispatch::Regexp',
        '/shop/42',
        table => ['/shop/(\d+)/?' => { app => 'Shop', rm => 'show' }]);

      is_deeply named,
      [
        ['event', 'GET /shop/(\d+)/?', undef],
        ['root',  'GET /shop/(\d+)/?', 'route'],
      ];
    };

  my $serve_psgi = sub ($path) {
    my $app = CGI::Application::Dispatch::PSGI->as_psgi(
      prefix => 'My',
      table  => \@table
    );
    capture {
      my $response = $app->({
        'psgi.version'    => [1, 1],
        'psgi.run_once'   => 1,
        'psgi.input'      => \*STDIN,
        'psgi.errors'     => \*STDERR,
        'psgi.url_scheme' => 'http',
        REQUEST_METHOD    => 'GET',
        SERVER_NAME       => 'example.com',
        SERVER_PORT       => 80,
        PATH_INFO         => $path,
      });
      my $body = $response->[2];
      if (ref $body ne 'ARRAY') {
        1 while defined $body->getline;
        $body->close;
      }
    };
  };

  it 'names the requests of CGI::Application::Dispatch::PSGI' => sub {
    return pass 'needs CGI::Application::Dispatch::PSGI and CGI::PSGI'
      if !$Has_psgi;
    $serve_psgi->('/shop/show/42');

    is_deeply named,
      [
        ['event', 'GET /:app/:rm/:id', undef],
        ['root',  'GET /:app/:rm/:id', 'route'],
      ];
  };

  it
    'traces what applications CGI::Application::Dispatch::PSGI creates call' =>
    sub {
      return pass 'needs CGI::Application::Dispatch::PSGI, CGI::PSGI and Plack'
      if !$Has_psgi || !$Has_plack;
      $serve_psgi->('/configured');
      my ($root) = grep { $_->{is_segment} } sent_spans->@*;

      is_deeply [$root->{name}, spans_of($root), discards],
      ['GET /:app', [[undef, 'configuration', 'ok', 'auto', 'root']], []];
    };
};

runtests;
