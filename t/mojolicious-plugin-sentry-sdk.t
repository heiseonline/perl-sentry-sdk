use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception throw_frame throw_frames);
use Local::Spec;

use Local::Options qw(with_options);
use Local::NeedsMojolicious;

use Local::Capture    qw(stderr_of);
use Local::Match      qw(anything is_matching timestamp);
use Local::Mock       qw(spy stub);
use Local::HttpStatus qw(HTTP_CREATED HTTP_INTERNAL_SERVER_ERROR HTTP_OK);
use IO::Select;
use IO::Socket::IP;
use Mock::Sentry::Delivery;
use Mojo::JSON qw(false true);
use Mojo::Server::Daemon;
use Mojo::Server::Prefork;
use Mojo::Server::PSGI;
use Mojolicious::Plugin::SentrySDK;
use Sentry::Internal::Runtime;
use Sentry::DSN;
use Sentry::SDK;
use Sentry::Transport::Http;
use Sentry::Internal::Tracing::PropagationContext;
use Sentry::Tracing::Span;
use Sentry::Transport::Memory;
use Mojo::IOLoop;
use Mojo::Promise;
use Scalar::Util 'weaken';
use Test::Mojo;
use Sentry::Internal::Process ();

# Whether the application has begun /slow, for the client to give up then
my $slow_started;

{

  package MyApp;
  use Mojo::Base 'Mojolicious', -signatures;

  use Mojo::UserAgent;

  sub startup ($self) {
    $self->plugin(
      'SentrySDK',
      {
        dsn =>
          'https://ff21cbe6ddaf4314833eabd2075e38e3@example.com/foo/bar/2',
        traces_sample_rate => 1,
        transport          => $MyApp::TRANSPORT,
      }
    );

    $self->hook(
      before_dispatch => sub ($c) {
        my $path = $c->req->url->path->to_string;
        $MyApp::HOOK_DIE_LINE = __LINE__ + 1;
        die 'hook boom' if $path eq '/hook-dies';
        Sentry::SDK->get_isolation_scope->set_transaction_name('GET My::Page')
          if $path eq '/renamed-in-hook';
        Sentry::SDK->add_breadcrumb({ category => 'hook', message => $path });
      }
    );

    # Rendering the exception page fails as well: the exception escapes
    # Mojolicious and reaches the reactor of the server
    $self->hook(
      before_render => sub ($c, $args) {
        my $fails = $c->stash->{exception} && $c->stash->{error_page_fails};
        $fails->() if $fails;
      }
    );

    $self->routes->get('/')->to('foo#index');
    $self->routes->get('/renamed')->to('foo#renamed');
    $self->routes->get('/renamed-in-hook')->to('foo#index');
    $self->routes->get('/renamed-dies')->to('foo#renamed_dies');
    $self->routes->get('/delayed')->to('foo#delayed');
    $self->routes->get('/throws')->to('foo#throws');
    $self->routes->get('/error-page-repeats')->to('foo#error_page_repeats');
    $self->routes->get('/error-page-fails')->to('foo#error_page_fails');
    $self->routes->get('/error-page-fails-alike/:kind')
      ->to('foo#error_page_fails_alike');
    $self->routes->get('/captures-and-replies')->to('foo#captures_and_replies');
    $self->routes->get('/dies-constant')->to('foo#dies_constant');
    $self->routes->get('/replies-constant')->to('foo#replies_constant');
    $self->routes->get('/replies-error-page-repeats')
      ->to('foo#replies_error_page_repeats');
    $self->routes->post('/login')->to('foo#index');
    $self->routes->get('/sets-user')->to('foo#sets_user');
    $self->routes->get('/promise-rejects')->to('foo#promise_rejects');
    $self->routes->get('/never-renders')->to('foo#never_renders');
    $self->routes->get('/slow')->to('foo#slow');
    $self->routes->get('/streamed')->to('foo#streamed');
    $self->routes->get('/large')->to('foo#large');
    $self->routes->get('/async-user')->to('foo#async_user');
    $self->routes->get('/helper-scope')->to('foo#helper_scope');
    $self->routes->get('/interleaved/:id')->to('foo#interleaved');
    $self->routes->websocket('/echo')->to(
      cb => sub ($c) {
        $c->on(message => sub ($c, $message) { $c->send("echo $message") });
      }
    );

    # Requests to the application itself; Mojolicious 9 does this already
    Scalar::Util::weaken($self->ua->server->app($self)->{app});
    $self->routes->get('/pong')
      ->to(cb => sub ($c) { $c->render(text => 'pong') });
    $self->routes->get('/named-callback')->to(cb => \&MyApp::status);
    $self->routes->get('/last-event-id')->to(
      cb => sub ($c) {
        $c->render(text => Sentry::SDK->last_event_id // 'none');
      }
    );
    $self->routes->under(
      '/bridged' => sub ($c) {
        Sentry::SDK->add_breadcrumb({ category => 'bridge', message => 'x' });
        return 1;
      }
    )->get('/')->to('foo#adds_breadcrumb');
    $self->routes->under(
      '/members' => sub ($c) {
        $c->render(text => 'log in first', status => 401);
        return undef;
      }
    )->get('/:id')->to('foo#adds_breadcrumb');
    $self->routes->get('/adds-breadcrumb')->to('foo#adds_breadcrumb');
    my $route = $self->routes->get('/dies')->to(controller => 'foo');
    $route->get('')->to(action => 'dies');
    $route->get('/nested/:foo')->to(action => 'dies');
  }

  sub status ($c) { $c->render(text => 'up') }

  package MyApp::Controller::Foo;
  use Mojo::Base 'Mojolicious::Controller', -signatures;

  sub index ($self) {
    use Try::Tiny;
    Sentry::SDK->add_breadcrumb({ category => 'foo', message => 'hello' });
    Sentry::SDK->capture_message('hello');

    $self->render(text => 'Hello World!');
  }

  sub renamed ($self) {
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_transaction_name('GET My::Page');
    });
    Sentry::SDK->capture_message('hello');
    $self->render(text => 'renamed');
  }

  sub renamed_dies ($self) {
    Sentry::SDK->get_current_scope->set_transaction_name('GET My::Page');
    die 'boom';
  }

  sub adds_breadcrumb ($self) {
    Sentry::SDK->add_breadcrumb({ category => 'foo', message => 'hello' });
    Sentry::SDK->capture_message('hello');
    $self->render(text => 'breadcrumb added!');
  }

  sub sets_user ($self) {
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_user({ id => 'request-user' });
      $scope->set_context(request_context => { foo => 'bar' });
    });
    $self->render(text => 'user set');
  }

  # Every step runs in another callback; timers make two requests take turns
  sub interleaved ($self) {
    my $id    = $self->param('id');
    my %delay = (a => [0.05, 0], b => [0, 0.1]);
    Sentry::SDK->set_user({ id => $id });
    $self->render_later;

    Mojo::IOLoop->timer(
      $delay{$id}[0] => sub {
        Sentry::SDK->set_tag(step => "timer $id");
        Sentry::SDK->add_breadcrumb({ message => "timer $id" });

        $self->ua->get_p('/pong')->then(sub (@) {
          Sentry::SDK->add_breadcrumb({ message => "promise $id" });

          # Mojo::Promise->timer is missing in Mojolicious 8.0
          my $timer = Mojo::Promise->new;
          Mojo::IOLoop->timer($delay{$id}[1] => sub { $timer->resolve });
          return $timer;
        })->then(sub (@) {
          $self->ua->get(
            '/pong' => sub (@) {
              Sentry::SDK->set_context(request => { id => $id });
              Sentry::SDK->capture_message("done $id");
              $self->render(text => $id);
            }
          );
        })->catch(sub ($error) {
          $self->reply->exception($error);
        });
      }
    );
  }

  sub delayed ($self) {
    $self->render_later;
    Mojo::IOLoop->timer(
      0 => sub { $self->render(text => 'later', status => 201) });
  }

  sub promise_rejects ($self) {
    return Mojo::Promise->new->reject('promise boom');
  }

  sub slow ($self) {
    $slow_started = 1;
    $self->render_later;
    Mojo::IOLoop->timer(
      0.2 => sub {
        return $self->render(text => 'slow') if $self->tx;
        $self->sentry->run_in_scope(
          sub ($scope) { Sentry::SDK->capture_message('too late') });
      }
    );
  }

  sub streamed ($self) {
    $self->res->headers->content_length(4);
    $self->write('pong');
    $self->finish;
  }

  sub large ($self) { $self->render(text => 'x' x 2**24) }

  sub never_renders ($self) {
    $self->render_later;
    Mojo::IOLoop->timer(0 => sub { $self->tx->res->code(204); $self->finish });
  }

  # Sets a user in the root scope, like a non-blocking callback would
  sub async_user ($self) {
    $self->render_later;
    Mojo::IOLoop->timer(
      0 => sub {
        Sentry::SDK->configure_scope(sub ($scope) {
          $scope->set_user({ id => 'leaked' });
        });
        $self->render(text => 'ok');
      }
    );
  }

  sub helper_scope ($self) {
    $self->render_later;
    Mojo::IOLoop->timer(
      0 => sub {
        $self->sentry->run_in_scope(sub ($scope) {
          $scope->set_tag(from => 'callback');
          Sentry::SDK->capture_message('in callback');
        });
        $self->render(text => 'ok');
      }
    );
  }

  our ($DIE_LINE, $THROW_LINE);

  sub dies ($self) {
    my $order_id = 42;
    $DIE_LINE = __LINE__ + 1;
    die 'boom';
  }

  sub throws ($self) {
    $THROW_LINE = __LINE__ + 1;
    Mojo::Exception->throw('thrown');
  }

  our ($ERROR_PAGE_DIE_LINE, $ERROR_PAGE_FAILS_DIE_LINE);

  # The same failure again, e.g. of a layout both pages use
  sub error_page_repeats ($self) {
    my $look_up_session = sub { die 'unknown session' };
    $self->stash(error_page_fails => $look_up_session);
    $look_up_session->();
  }

  # The same message, thrown at another place
  our %UNAVAILABLE_LINE;

  sub error_page_fails_alike ($self) {
    my $kind = $self->param('kind');
    $self->stash(error_page_fails => sub { unavailable_in_page($kind) });
    unavailable_in_action($kind);
  }

  sub unavailable_in_action ($kind) {
    $UNAVAILABLE_LINE{action} = __LINE__ + 1;
    $kind eq 'string'
      ? die "unavailable\n"
      : Mojo::Exception->throw('unavailable');
  }

  sub unavailable_in_page ($kind) {
    $UNAVAILABLE_LINE{page} = __LINE__ + 1;
    $kind eq 'string'
      ? die "unavailable\n"
      : Mojo::Exception->throw('unavailable');
  }

  # Long-lived, as in a constant
  my $constant = Mojo::Exception->new('constant');
  sub dies_constant    ($self) { die $constant }
  sub replies_constant ($self) { $self->reply->exception($constant) }

  sub captures_and_replies ($self) {
    my $exception = Mojo::Exception->new('captured');
    Sentry::SDK->capture_exception($exception);
    $self->reply->exception($exception);
  }

  # Inside the request, where the SDK's die handler is in front already
  sub replies_error_page_repeats ($self) {
    my $look_up_session = sub { die 'unknown session' };
    $self->stash(error_page_fails => $look_up_session);
    eval { $look_up_session->(); 1 } or $self->reply->exception($@);
  }

  sub error_page_fails ($self) {
    $self->stash(
      error_page_fails => sub {
        $ERROR_PAGE_DIE_LINE = __LINE__ + 1;
        die 'error page failed';
      }
    );
    $ERROR_PAGE_FAILS_DIE_LINE = __LINE__ + 1;
    die 'boom';
  }
}

{

  package MyAppWithoutDsn;
  use Mojo::Base 'Mojolicious', -signatures;

  sub startup ($self) {
    $self->plugin('SentrySDK', {});
    $self->routes->get('/')->to(cb => sub ($c) { $c->render(text => 'ok') });
  }
}

# What the requests to Sentry carried: events (and other items) as their
# payload, the spans of span envelopes one by one (root spans, of requests,
# as type root_span) with plain attribute values. named leaves out the
# other spans.
sub sent_items ($requests) {
  return [
    map {
      my $type = $_->{envelope}{items}[0]{header}{type};
      $type eq 'span'
        ? map {
          +{
            type => $_->{is_segment} ? 'root_span' : 'span',
            body => plain_span($_)
          }
        } $_->{body}{items}->@*
        : { type => $type, body => $_->{body} }
    } $requests->@*
  ];
}

sub plain_span ($span) {
  my $attributes = $span->{attributes};
  return { $span->%*,
    attributes =>
      { map { ($_ => $attributes->{$_}{value}) } keys $attributes->%* }, };
}

sub root_spans ($requests) {
  return [map { $_->{body} }
    grep { $_->{type} eq 'root_span' } sent_items($requests)->@*];
}

sub named ($requests) {
  return [
    map {
      $_->{type} eq 'root_span'
        ? [
          'root_span',
          $_->{body}{name},
          $_->{body}{attributes}{'sentry.segment.name.source'}
        ]
        : [$_->{type}, $_->{body}{transaction}, undef]
    } grep { $_->{type} ne 'span' } sent_items($requests)->@*
  ];
}

# The exceptions of the events sent: type, value, mechanism
sub thrown_exceptions ($http) {
  return [map { +{ thrown_exception($_->{body})->%{qw(type value mechanism)} } }
    grep { $_->{envelope}{items}[0]{header}{type} eq 'event' }
      $http->requests->@*];
}

# A breadcrumb as sent, at any time
sub crumb (%fields) {
  return { timestamp => timestamp(), %fields };
}

# Those of a request to /adds-breadcrumb
my $adds_breadcrumb = [
  crumb(category => 'hook', message => '/adds-breadcrumb'),
  crumb(category => 'foo',  message => 'hello'),
];

# Records the timers set on it: [seconds, callback]
package Local::RecordingLoop {
  use Sentry::Internal::Base -base;

  has timers => (is => 'lazy', default => sub { [] });

  sub timer ($self, $after, $cb) {
    push $self->timers->@*, [$after, $cb];
    return;
  }
}

describe 'Mojolicious::Plugin::SentrySDK' => sub {
  my $t;
  my $http;

  before each => sub {
    $http = Mock::Sentry::Delivery->new;

    # The transport of the application's client, posting to $http
    local $MyApp::TRANSPORT = Sentry::Transport::Http->new(
      dsn => Sentry::DSN->parse(
        'https://ff21cbe6ddaf4314833eabd2075e38e3@example.com/foo/bar/2')
        ->value,
      delivery          => $http,
      loop_delivery     => $http->loop,
      background_sender => 0,
    );
    $t = Test::Mojo->new('MyApp');
  };

  it 'initializes the SDK when it is registered' => sub {
    Sentry::SDK->init({});
    my $app = MyApp->new;

    is_deeply [
      Sentry::SDK->get_client->is_active,
      Sentry::SDK->get_client->get_options->{project_root},
      ],
      [1, $app->home->to_string];
  };

  it 'does not crash the application' => sub {
    $t->get_ok('/')->status_is(HTTP_OK)->content_is('Hello World!');
  };

  it 'captures exceptions' => sub {
    $t->get_ok('/dies')->status_is(HTTP_INTERNAL_SERVER_ERROR);

    # The event; the root span of the request
    is $http->requests->@*, 2;
    is_deeply [map { $_->{envelope}{items}[0]{header}{type} }
        $http->requests->@*], ['event', 'span'];

    is_deeply [
      thrown_exception($http->requests->[0]{body})->{mechanism},
      $http->requests->[0]{body}{level}
      ],
      [{ type => 'auto.http.mojolicious', handled => false }, 'error'];
  };

  it 'sends the variables of the frames of an action' => sub {
    $t->get_ok('/dies')->status_is(HTTP_INTERNAL_SERVER_ERROR);

    my ($innermost) = reverse throw_frames($http->requests->[0]{body})->@*;
    my %vars = ($innermost->{vars} // {})->%*;
    $vars{'$self'} =~ s/\(0x\w+\)\z//;
    is_deeply [$innermost->{function}, \%vars],
      [
        'MyApp::Controller::Foo::dies',
        { '$order_id' => 42, '$self' => 'MyApp::Controller::Foo=HASH' }
      ];
  };

  it 'registers breadcrumbs' => sub {
    # Sentry-Requests are ignored in the MojoUserAgent integration
    my %do_not_track = ('x-sentry-auth' => 1);
    %do_not_track = ();
    $t->get_ok('/adds-breadcrumb' => \%do_not_track)
      ->status_is(HTTP_OK)
      ->content_is('breadcrumb added!');

    # Notification; Transaction
    is $http->requests->@*, 2;

    my %event = $http->requests->[0]{body}->%*;

    is_matching [@event{qw(message level)}, $event{breadcrumbs}{values}],
      [
        'hello', 'info',
        [
          crumb(category => 'hook', message => '/adds-breadcrumb'),
          crumb(category => 'foo',  message => 'hello'),
        ]
      ];
  };

  it 'nested route has full transaction name' => sub {
    $t->get_ok('/dies/nested/1')->status_is(HTTP_INTERNAL_SERVER_ERROR);
    is $http->requests->@*, 2;

    my %event = $http->requests->[0]{body}->%*;

    is $event{transaction} => 'GET /dies/nested/:foo';

  };

  it 'gives the root span the route matched' => sub {
    $t->get_ok('/dies/nested/1')->status_is(HTTP_INTERNAL_SERVER_ERROR);

    my ($root) = root_spans($http->requests)->@*;
    is_deeply [
      $root->{name},
      $root->{attributes}->@{qw(sentry.segment.name.source http.route)}
      ],
      ['GET /dies/nested/:foo', 'route', '/dies/nested/:foo'];
  };

  # Anonymous callbacks have no name of their own, also once the SDK named
  # them after their route for their frames
  it 'gives the root span the action that ran' => sub {
    $t->get_ok($_)
      for qw(/dies/nested/1 /bridged /named-callback /pong /pong);
    Mojo::IOLoop->one_tick while root_spans($http->requests)->@* < 5;

    is_deeply [map { [$_->{name}, $_->{attributes}{'code.function.name'}] }
        root_spans($http->requests)->@*],
      [
        ['GET /dies/nested/:foo', 'MyApp::Controller::Foo::dies'],
        ['GET /bridged',          'MyApp::Controller::Foo::adds_breadcrumb'],
        ['GET /named-callback',   'MyApp::status'],
        ['GET /pong',             undef],
        ['GET /pong',             undef],
      ];
  };

  it 'sets the status of the root span of a failed request' => sub {
    $t->get_ok('/dies')->status_is(HTTP_INTERNAL_SERVER_ERROR);

    my ($root) = root_spans($http->requests)->@*;
    is_deeply [
      $root->{status},
      $root->{attributes}->@{
        qw(http.response.status_code sentry.op sentry.origin sentry.module.Mojolicious)
      }
      ],
      [
        'error',       500,
        'http.server', 'auto.http.mojolicious',
        "$Mojolicious::VERSION"
      ];
  };

  it 'keeps the exception of the application when capturing fails' => sub {
    stub('Sentry::Client', 'capture_exception', sub { die "sdk broken\n" });
    my $rendered_exception;
    $t->app->hook(
      before_render => sub ($c, $args) {
        $rendered_exception //= $c->stash("exception");
      }
    );

    my $stderr = stderr_of {
      $t->get_ok('/dies')->status_is(HTTP_INTERNAL_SERVER_ERROR);
    };

    like "$rendered_exception", qr/^boom/;
    like $stderr,               qr/sdk broken/;
  };

  it 'keeps breadcrumbs of bridges in the request scope' => sub {
    $t->get_ok('/bridged')->status_is(HTTP_OK);

    is_matching $http->requests->[0]{body}{breadcrumbs}{values},
      [
        crumb(category => 'hook',   message => '/bridged'),
        crumb(category => 'bridge', message => 'x'),
        crumb(category => 'foo',    message => 'hello'),
      ];
  };

  it 'leaves the scopes of the process untouched' => sub {
    $t->get_ok('/sets-user')->status_is(HTTP_OK);

    is_deeply [
      map { [
        $_->user, $_->contexts,
        [grep { $_->{category} eq 'hook' } $_->breadcrumbs->@*]
      ] } Sentry::SDK->get_isolation_scope,
      Sentry::SDK->get_current_scope
      ],
      [[undef, {}, []], [undef, {}, []]];
  };

  it 'keeps breadcrumbs of hooks in the request scope' => sub {
    $t->get_ok('/adds-breadcrumb')->status_is(HTTP_OK);

    my @leftovers = grep { $_->{category} =~ /\A(?:hook|foo)\z/ }
      Sentry::SDK->get_isolation_scope->breadcrumbs->@*;
    is_matching [$http->requests->[0]{body}{breadcrumbs}{values},
      \@leftovers], [$adds_breadcrumb, []];
  };

  it 'does not leak breadcrumbs of the root scope into requests' => sub {
    Sentry::SDK->add_breadcrumb({ category => 'outside', message => 'x' });

    $t->get_ok('/adds-breadcrumb')->status_is(HTTP_OK);

    is_matching $http->requests->[0]{body}{breadcrumbs}{values},
      $adds_breadcrumb;
  };

  it 'captures exceptions thrown in hooks' => sub {
    $t->get_ok('/hook-dies')->status_is(HTTP_INTERNAL_SERVER_ERROR);

    my $event = $http->requests->[0]{body};
    is_deeply [
      !!($event->{exception}{values}[0]{value} =~ /hook boom/),
      $event->{request}{method}
      ],
      [!!1, 'GET'];
  };

  # As without Mojolicious (e.g. under FastCGI), not as the Mojo::Exception
  # Mojolicious wraps them in; one the application throws stays one, with
  # the frame of its throw also where Mojolicious traced from its caller
  it 'reports string exceptions of actions and hooks as strings' => sub {
    $t->get_ok($_)->status_is(HTTP_INTERNAL_SERVER_ERROR)
      for '/dies', '/hook-dies', '/throws';

    my @exceptions
      = map { thrown_exception($_->{body}) }
      grep  { $_->{envelope}{items}[0]{header}{type} eq 'event' }
      $http->requests->@*;
    my @innermost = map { $_->{stacktrace}{frames}[-1] } @exceptions;
    is_deeply [
      [map { [$_->@{qw(type value module)}] } @exceptions],
      [map { [$_->@{qw(function lineno)}] } @innermost],
      ],
      [
        [
          ['Error',           'boom',      undef],
          ['Error',           'hook boom', undef],
          ['Mojo::Exception', 'thrown',    'Mojo::Exception'],
        ],
        [
          ['MyApp::Controller::Foo::dies', $MyApp::Controller::Foo::DIE_LINE],
          ['MyApp::__ANON__',              $MyApp::HOOK_DIE_LINE],
          [
            'MyApp::Controller::Foo::throws',
            $MyApp::Controller::Foo::THROW_LINE
          ],
        ],
      ];
  };

  # The exception escapes the application: the reactor of the server warns
  # about it, the client gets no response
  describe 'when rendering the exception page fails' => sub {
    my $exceptions_of = sub ($path) {
      my $ua = $t->ua->inactivity_timeout(0.5);
      my @warnings;
      local $SIG{__WARN__} = sub { push @warnings, @_ };
      $ua->get($path);

      # Closes the connection the application left
      $ua->server->restart;
      fail 'no warning of the reactor' if !@warnings;
      return [
        map {
          my $exception = thrown_exception($_->{body});
          +{
            $exception->%{qw(type value mechanism)},
            transaction => $_->{body}{transaction},
            throw_frame => [throw_frame($_->{body})->@{qw(function lineno)}],
          }
        } grep { $_->{envelope}{items}[0]{header}{type} eq 'event' }
          $http->requests->@*
      ];
    };
    my $in_request = { type => 'auto.http.mojolicious', handled => false };
    my $in_reactor
      = { type => 'auto.function.mojo_reactor', handled => false };
    my $unknown_session = sub ($mechanism, $transaction) {
      return {
        type        => 'Error',
        value       => 'unknown session',
        mechanism   => $mechanism,
        transaction => $transaction,
        throw_frame => ['MyApp::Controller::Foo::__ANON__', anything()],
      };
    };

    it 'reports it once if it repeats the reported failure' => sub {
      is_matching $exceptions_of->('/error-page-repeats'),
        [$unknown_session->($in_request, 'GET /error-page-repeats')];
    };

    it 'also if the application renders the page itself' => sub {
      is_matching $exceptions_of->('/replies-error-page-repeats'),
        [$unknown_session->($in_request, 'GET /replies-error-page-repeats')];
    };

    it 'reports another failure where it was thrown, in the request' => sub {
      is_deeply $exceptions_of->('/error-page-fails'),
        [
          {
            type        => 'Error',
            value       => 'boom',
            mechanism   => $in_request,
            transaction => 'GET /error-page-fails',
            throw_frame => [
              'MyApp::Controller::Foo::error_page_fails',
              $MyApp::Controller::Foo::ERROR_PAGE_FAILS_DIE_LINE
            ],
          },
          {
            type        => 'Error',
            value       => 'error page failed',
            mechanism   => $in_reactor,
            transaction => 'GET /error-page-fails',
            throw_frame => [
              'MyApp::Controller::Foo::__ANON__',
              $MyApp::Controller::Foo::ERROR_PAGE_DIE_LINE
            ],
          },
        ];
    };

    for my $kind (qw(string object)) {
      it "reports the same message from another place ($kind)" => sub {
        my $unavailable = sub ($mechanism, $where) {
          return {
            type        => $kind eq 'string' ? 'Error' : 'Mojo::Exception',
            value       => 'unavailable',
            mechanism   => $mechanism,
            transaction => 'GET /error-page-fails-alike/:kind',
            throw_frame => [
              "MyApp::Controller::Foo::unavailable_in_$where",
              $MyApp::Controller::Foo::UNAVAILABLE_LINE{$where}
            ],
          };
        };
        is_deeply $exceptions_of->("/error-page-fails-alike/$kind"),
          [
            $unavailable->($in_request, 'action'),
            $unavailable->($in_reactor, 'page')
          ];
      };
    }
  };

  it
    'renders an exception the application captured without capturing it again'
    => sub {
      $t->get_ok('/captures-and-replies')
      ->status_is(HTTP_INTERNAL_SERVER_ERROR);

      is_deeply thrown_exceptions($http),
      [{
        type      => 'Mojo::Exception',
        value     => 'captured',
        mechanism => { type => 'generic', handled => true },
      }];
    };

  # Its exception counts as reported as long as it lives
  it 'reports a long-lived exception object in every request' => sub {
    $t->get_ok($_)->status_is(HTTP_INTERNAL_SERVER_ERROR)
      for '/replies-constant', '/dies-constant', '/dies-constant';

    is_deeply thrown_exceptions($http),
      [
        ({
          type      => 'Mojo::Exception',
          value     => 'constant',
          mechanism => { type => 'auto.http.mojolicious', handled => false },
        }) x 3
      ];
  };

  it 'links the errors of each request' => sub {

    # The test's user agent propagates the trace of its scope
    Sentry::SDK->continue_trace({}, sub ($) { $t->get_ok('/hook-dies') })
      for 1 .. 2;

    my @trace_ids
      = map { $_->{body}{contexts}{trace}{trace_id} // 'none' }
      grep  { $_->{envelope}{items}[0]{header}{type} eq 'event' }
      $http->requests->@*;
    is_deeply [scalar @trace_ids, $trace_ids[0] ne $trace_ids[1]], [2, 1];
  };

  it 'ends the root span of a delayed response' => sub {
    $t->get_ok('/delayed')->status_is(HTTP_CREATED)->content_is('later');

    is scalar $http->requests->@*, 1;

    my ($root) = root_spans($http->requests)->@*;
    is_deeply [$root->{name},
      $root->{attributes}{'http.response.status_code'}],
      ['GET /delayed', 201];
  };

  # The environment holds only what a CGI one would, not the process's
  it 'filters credentials and personal data' => sub {
    local $ENV{SERVER_NAME} = 'example.org';
    local $ENV{DB_PASSWORD} = 'secret';

    $t->post_ok('/login?token=abc&page=2' =>
        { Authorization => 'Basic abc', Cookie => 'session=abc' } => form =>
        { user          => 'jane', password => 'secret' })->status_is(HTTP_OK);

    my $request = $http->requests->[0]{body}{request};
    is_deeply [
      !!($request->{url} =~ m{^http://127\.0\.0\.1:\d+/login$}),
      $request->@{qw(query_string data cookies env)},
      $request->{headers}->@{qw(Authorization Cookie)},
      ],
      [
        !!1,
        { token => '[Filtered]', page     => 2 },
        { user  => 'jane',       password => '[Filtered]' },
        undef,
        { SERVER_PORT => $t->ua->server->url->port },
        '[Filtered]',
        '[Filtered]',
      ];
  };

  # Also commands serving no request (hypnotoad hot deploys and stops,
  # routes, job workers) and the manager of a preforking server: the
  # release health is that of the requests
  it 'sends no session of the program, also without requests' => sub {
    Sentry::Internal::Process->reset_for_tests;
    my $transport = Sentry::Transport::Memory->new;
    Mojolicious->new->plugin(
      SentrySDK => {
        dsn       => 'https://key@example.com/1',
        release   => 'app@1.0',
        transport => $transport,
      }
    );
    my $web = Sentry::Internal::Runtime->is_web_application;
    Sentry::SDK->close;

    is_deeply [
      $web, [map { $_->type } map { $_->items->@* } $transport->envelopes->@*]
      ],
      [1, []];
  };

  # So that its processes survive them while they exit (see
  # t/mojolicious-prefork.t)
  describe 'ignores the signals of preforking servers at exit' => sub {
    my $app;
    my $signals
      = sub { [Sentry::Internal::Runtime->signals_ignored_after_server] };
    before each =>
      sub { Sentry::Internal::Process->reset_for_tests; $app = MyApp->new };

    # Taken over, the handlers outside of the server would ignore these
    # signals in the rest of the test
    after each => sub {
      Sentry::Internal::Process->reset_for_tests;
      $SIG{$_} = 'DEFAULT' for qw(QUIT TTIN TTOU USR2);
    };

    it 'not those of other servers' => sub {
      local @SIG{qw(QUIT TTIN TTOU)} = (sub { }) x 3;
      $app->plugins->emit_hook(
        before_server_start => Mojo::Server::Daemon->new(app => $app),
        $app
      );

      is_deeply $signals->(), [];
    };

    # The prefork command: Prefork sets its handlers with local first
    it 'once the server starts' => sub {
      local @SIG{qw(QUIT TTIN TTOU)} = (sub { }) x 3;
      $app->plugins->emit_hook(
        before_server_start => Mojo::Server::Prefork->new(app => $app),
        $app
      );

      is_deeply $signals->(), [qw(QUIT TTIN TTOU)];
    };

    # Hypnotoad starts the server before Prefork sets them
    it 'once the manager waits' => sub {
      my $server = Mojo::Server::Prefork->new(app => $app);
      local $SIG{USR2} = sub { };
      $app->plugins->emit_hook(before_server_start => $server, $app);
      my $at_start = $signals->();
      local @SIG{qw(QUIT TTIN TTOU)} = (sub { }) x 3;
      $server->emit('wait');

      is_deeply [$at_start, $signals->()],
        [['USR2'], [qw(QUIT TTIN TTOU USR2)]];
    };
  };

  # A worker waiting for requests sends its sessions, logs and spans once
  # they are due, not with its next request
  it 'checks what is due while a server waits for requests' => sub {
    my $app = MyApp->new;
    my @timers;
    my $loop     = Local::RecordingLoop->new(timers => \@timers);
    my $send_due = stub('Sentry::Client', 'send_due', sub (@) { !!0 });
    stub('Sentry::Internal::Transport::Delivery::Mojo',
      'is_usable', sub ($) { !!1 });
    $app->plugins->emit_hook(before_server_start => $_, $app)
      for map { Mojo::Server::Daemon->new(app => $app, ioloop => $loop) } 1, 2;
    $app->plugins->emit_hook(before_server_start => $_, $app)
      for Mojo::Server::PSGI->new(app => $app);
    $timers[0][1]->($loop);

    is_deeply [[map { $_->[0] } @timers], scalar $send_due->calls->@*],
      [[5, 5], 1];
  };

  # Before the loop delivery takes requests (e.g. in a worker that served
  # none yet), the blocking one would send and keep its connection for good
  it 'leaves the check out until the loop sends in the background' => sub {
    my $app = MyApp->new;
    my @timers;
    my $loop     = Local::RecordingLoop->new(timers => \@timers);
    my $send_due = stub('Sentry::Client', 'send_due', sub (@) { !!0 });
    stub('Sentry::Internal::Transport::Delivery::Mojo',
      'is_usable', sub ($) { !!0 });
    $app->plugins->emit_hook(
      before_server_start =>
        Mojo::Server::Daemon->new(app => $app, ioloop => $loop),
      $app
    );
    $timers[0][1]->($loop);

    is_deeply [scalar @timers, scalar $send_due->calls->@*], [2, 0];
  };

  # Its sends would run alongside on a second connection; they wait for
  # the next check, soon: logs and metrics wait for it
  it 'checks again soon while requests to Sentry are pending' => sub {
    my $app = MyApp->new;
    my @timers;
    my $loop     = Local::RecordingLoop->new(timers => \@timers);
    my $send_due = stub('Sentry::Client', 'send_due', sub (@) { !!0 });
    stub('Sentry::Internal::Transport::Delivery::Mojo',
      'is_usable', sub ($) { !!1 });
    stub('Sentry::Internal::Transport::Delivery::Mojo',
      'is_idle', sub ($) { !!0 });
    $app->plugins->emit_hook(
      before_server_start =>
        Mojo::Server::Daemon->new(app => $app, ioloop => $loop),
      $app
    );
    $timers[0][1]->($loop);

    is_deeply [[map { $_->[0] } @timers], scalar $send_due->calls->@*],
      [[5, 1], 0];
  };

  it 'gives traces_sampler the request' => sub {
    my @requests;
    $t->app->hook(
      before_server_start => sub {
        with_options(
          Sentry::SDK->get_client,
          traces_sample_rate => undef,
          traces_sampler     => sub ($context) {
            push @requests,
              { map { ($_ => $context->{$_}) }
                grep {/\A(?:url|http\.request)\./} keys $context->%* };
            return 0;
          }
        );
      }
    );
    # Headers of their own and a body: user agents of Mojolicious versions
    # differ
    $t->get_ok(
      '/?page=2' => {
        'X-Probe'         => 'health',
        'User-Agent'      => 'test',
        'Accept-Encoding' => 'identity',
      } => 'x'
    )->status_is(HTTP_OK);
    my $url = $t->ua->server->url->path('/')->query('');

    # The test's user agent passes on its trace
    is_matching \@requests,
      [{
        'http.request.header.sentry-trace'    => [anything],
        'http.request.header.baggage'         => [anything],
        'url.full'                            => "$url",
        'url.path'                            => '/',
        'url.scheme'                          => 'http',
        'url.query'                           => 'page=2',
        'http.request.method'                 => 'GET',
        'http.request.header.host'            => [$url->host_port],
        'http.request.header.x-probe'         => ['health'],
        'http.request.header.user-agent'      => ['test'],
        'http.request.header.accept-encoding' => ['identity'],
        'http.request.header.content-length'  => ['1'],
      }];
  };

  # Not where the application puts it: what it sets is sent as set
  it 'filters the session cookie, whatever its name' => sub {
    $t->app->sessions->cookie_name('my_app');
    $t->app->hook(
      before_server_start => sub {
        with_options(Sentry::SDK->get_client, send_default_pii => 1);
      }
    );
    $t->app->hook(
      before_dispatch => sub ($c) {
        Sentry::SDK->set_extra(cookies => { my_app => 'abc', lang => 'de' });
      }
    );

    $t->get_ok('/' => { Cookie => 'my_app=abc; lang=de' })
      ->status_is(HTTP_OK);

    my $event = $http->requests->[0]{body};
    is_deeply [
      $event->{request}{cookies},
      $event->{request}{headers}{Cookie},
      $event->{request}{env}{REMOTE_ADDR},
      $event->{extra}{cookies},
      ],
      [
        { my_app => '[Filtered]', lang => 'de' },
        '[Filtered]',
        '127.0.0.1',
        { my_app => 'abc', lang => 'de' },
      ];
  };

  describe 'behind a reverse proxy' => sub {
    my %FORWARDED = (
      'X-Forwarded-Proto' => 'https',
      'X-Forwarded-For'   => '198.51.100.1, 203.0.113.7',
    );

    # The request data of an error, as the server sees the request
    my $request_data = sub ($send_default_pii = 1) {
      $t->app->hook(
        before_server_start => sub {
          with_options(Sentry::SDK->get_client,
            send_default_pii => $send_default_pii);
        }
      );
      $t->get_ok('/dies' => \%FORWARDED)
        ->status_is(HTTP_INTERNAL_SERVER_ERROR);
      my $request = $http->requests->[0]{body}{request};
      return {
        url         => $request->{url} =~ s/:\d+\//:port\//r,
        remote_addr => $request->{env}{REMOTE_ADDR},
        forwarded   => $request->{headers}{'X-Forwarded-For'},
      };
    };

    it 'takes scheme and client from X-Forwarded-* like Mojolicious' => sub {
      local $ENV{MOJO_REVERSE_PROXY} = 1;

      is_deeply $request_data->(),
        {
          url         => 'https://127.0.0.1:port/dies',
          remote_addr => '203.0.113.7',
          forwarded   => '198.51.100.1, 203.0.113.7',
        };
    };

    it 'ignores X-Forwarded-* without' => sub {
      is_deeply $request_data->(),
        {
          url         => 'http://127.0.0.1:port/dies',
          remote_addr => '127.0.0.1',
          forwarded   => '198.51.100.1, 203.0.113.7',
        };
    };

    it 'sends no client address without send_default_pii' => sub {
      local $ENV{MOJO_REVERSE_PROXY} = 1;

      is_deeply $request_data->(0),
        {
          url         => 'https://127.0.0.1:port/dies',
          remote_addr => undef,
          forwarded   => '[Filtered]',
        };
    };

    # Newer Mojolicious: the last address no trusted proxy added
    it 'trusts the proxies Mojolicious trusts' => sub {
      return pass 'trusted_proxies needs a newer Mojolicious'
        if !Mojo::Server->can('trusted_proxies');
      local $ENV{MOJO_TRUSTED_PROXIES} = '127.0.0.1, 203.0.113.0/24';

      is_deeply $request_data->(),
        {
          url         => 'https://127.0.0.1:port/dies',
          remote_addr => '198.51.100.1',
          forwarded   => '198.51.100.1, 203.0.113.7',
        };
    };
  };

  it 'does not leak controllers' => sub {
    my $controller;
    $t->app->hook(after_dispatch => sub ($c) { weaken($controller = $c) });

    $t->get_ok('/')->status_is(HTTP_OK);
    $t->get_ok('/dies')->status_is(HTTP_INTERNAL_SERVER_ERROR);

    ok !defined $controller;
  };

  it 'keeps the response when the SDK fails' => sub {
    stub('Sentry::Tracing::Span', 'end',      sub { die "sdk broken\n" });
    stub('Sentry::Client', 'capture_message', sub { die "sdk broken\n" });

    my $stderr = stderr_of {
      $t->get_ok('/')->status_is(HTTP_OK)->content_is('Hello World!');
    };
    like $stderr, qr/sdk broken/;
  };

  it 'captures rejected promises' => sub {
    return pass 'promise actions need Mojolicious 9'
      if $Mojolicious::VERSION < 9;

    $t->get_ok('/promise-rejects')->status_is(HTTP_INTERNAL_SERVER_ERROR);

    like $http->requests->[0]{body}{exception}{values}[0]{value},
      qr/promise boom/;
  };

  it 'ends the root span of requests that are never rendered' => sub {
    $t->get_ok('/never-renders')->status_is(204);
    Mojo::IOLoop->one_tick while !$http->requests->@*;

    is_deeply named($http->requests),
      [['root_span', 'GET /never-renders', 'route']];
  };

  describe 'requests the application renamed' => sub {

    for my $case (
      ['in an action', '/renamed',         HTTP_OK],
      ['in a hook',    '/renamed-in-hook', HTTP_OK],
      ['before dying', '/renamed-dies',    HTTP_INTERNAL_SERVER_ERROR],
    ) {
      my ($where, $path, $status) = $case->@*;
      it "carry the name given $where" => sub {
        $t->get_ok($path)->status_is($status);
        Mojo::IOLoop->one_tick while $http->requests->@* < 2;

        is_deeply named($http->requests),
          [
            ['event',     'GET My::Page', undef],
            ['root_span', 'GET My::Page', 'custom'],
          ];
      };
    }
  };

  # Scanners and typos would make a name per path: the span spec's
  # low-cardinality name of a server span without route is the method
  it 'names the root spans of unrouted requests after their method' => sub {
    $t->get_ok('/not-found/1')->status_is(404);
    $t->post_ok('/wp-login.php')->status_is(404);
    Mojo::IOLoop->one_tick while root_spans($http->requests)->@* < 2;

    is_deeply [
      map { [
        $_->{name},
        $_->{attributes}->@{qw(sentry.segment.name.source http.route)},
        $_->{status},
      ] } root_spans($http->requests)->@*
      ],
      [['GET', 'route', undef, 'error'], ['POST', 'route', undef, 'error']];
  };

  # The route matched, though its bridge let no action run (e.g. a login
  # check)
  it 'names requests a bridge stops after their route' => sub {
    $t->get_ok('/members/42')->status_is(401);
    Mojo::IOLoop->one_tick while !$http->requests->@*;

    my ($root) = root_spans($http->requests)->@*;
    is_deeply [
      $root->{name},
      $root->{attributes}->@{qw(sentry.segment.name.source http.route)},
      ],
      ['GET /members/:id', 'route', '/members/:id'];
  };

  it 'names requests of methods it does not know _OTHER' => sub {
    $t->request_ok($t->ua->build_tx(FOO => '/not-found'))->status_is(404);
    Mojo::IOLoop->one_tick while !$http->requests->@*;

    is root_spans($http->requests)->[0]{name}, '_OTHER';
  };

  it 'records no span for static files' => sub {
    $t->get_ok('/favicon.ico')->status_is(HTTP_OK);
    $t->get_ok('/pong')->status_is(HTTP_OK);
    Mojo::IOLoop->one_tick while $http->requests->@* < 1;

    is_deeply [map { $_->{name} } root_spans($http->requests)->@*],
      ['GET /pong'];
  };

  # The client gives up once the application has begun, not after a fixed
  # time: on a slow machine the application could have answered by then
  it 'ends the root span of a request the client gave up without error' =>
    sub {
      my $url = $t->ua->server->nb_url;
      $slow_started = 0;
      Mojo::IOLoop->client(
        { address => $url->host, port => $url->port },
        sub ($loop, $error, $stream) {
          $stream->write(
            "GET /slow HTTP/1.1\x0d\x0aHost: localhost\x0d\x0a\x0d\x0a");
          my $poll;
          $poll = Mojo::IOLoop->recurring(
            0.001 => sub ($loop) {
              return if !$slow_started;
              $loop->remove($poll);
              $stream->close;
            }
          );
        }
      );
      Mojo::IOLoop->one_tick while !$http->requests->@*;

      # until the application has noticed
      Mojo::IOLoop->timer(0.3 => sub { Mojo::IOLoop->stop });
      Mojo::IOLoop->start;

      my ($root, $event) = map { $_->{body} } sent_items($http->requests)->@*;
      is_matching [$root->{status}, $event->{message},
        $event->{breadcrumbs}{values}],
      [
        'ok',
        'too late',
        [
          crumb(category => 'hook', message => '/slow'),
          crumb(
            category => 'http',
            level    => 'info',
            message  => 'The connection closed before the response was complete'
          ),
        ]
      ];
    };

  it 'ends the root span of a response the client stopped reading' => sub {
    my $url = $t->ua->server->nb_url;
    Mojo::IOLoop->client(
      { address => $url->host, port => $url->port },
      sub ($loop, $error, $stream) {
        $stream->on(read => sub ($stream, @) { $stream->close });
        $stream->write(
          "GET /large HTTP/1.1\x0d\x0aHost: localhost\x0d\x0a\x0d\x0a");
      }
    );
    Mojo::IOLoop->one_tick while !$http->requests->@*;

    my ($root) = root_spans($http->requests)->@*;
    is_deeply [$root->{status},
      $root->{attributes}{'http.response.status_code'}],
      ['ok', HTTP_OK];
  };

  # Like nginx, which closes the connection to the application as soon as it
  # has the bytes the Content-Length announced. Before Mojolicious 9.52 every
  # response, since then only a streamed one, takes the daemon another write
  # cycle to finish, after which the connection is gone.
  for my $path ('/pong', '/streamed') {
    it
      "ends the root span of $path closed after its last byte with its status"
      => sub {
        my $url = $t->ua->server->nb_url;
        my $client
        = IO::Socket::IP->new(PeerHost => $url->host, PeerPort => $url->port,)
        or die "Cannot connect: $@";
        my $response = '';
        $t->app->hook(
          after_dispatch => sub ($c) {
            Mojo::IOLoop->stream($c->tx->connection)->on(
              write => sub ($stream, $bytes) {

                # Loopback connections may take a moment to deliver
                my $written = length($response) + length $bytes;
                $client->sysread($response, 65536, length $response)
                while length $response < $written
                && IO::Select->new($client)->can_read(1);
                my ($length) = $response =~ /^Content-Length: (\d+)/mi;
                my ($body)   = $response =~ /\x0d\x0a\x0d\x0a(.*)\z/s;
                $client->close if defined $body && length $body == $length;
              }
            );
          }
        );
        $client->syswrite("GET $path HTTP/1.0\x0d\x0a\x0d\x0a");
        Mojo::IOLoop->one_tick while !$http->requests->@*;

        my ($root) = root_spans($http->requests)->@*;
        is_deeply [
          $response =~ /(pong)\z/, $root->{status},
          $root->{attributes}{'http.response.status_code'}
        ],
        ['pong', 'ok', HTTP_OK];
      };
  }

  it 'ends the root span of a WebSocket with the handshake' => sub {
    my $stderr = stderr_of {
      $t->websocket_ok('/echo')
        ->send_ok('hi')
        ->message_ok->message_is('echo hi')->finish_ok;
      Mojo::IOLoop->one_tick while !$http->requests->@*;
    };

    is_deeply [
      $stderr,
      named($http->requests),
      root_spans($http->requests)
        ->[0]{attributes}{'http.response.status_code'},
      ],
      ['', [['root_span', 'GET /echo', 'route']], 101];
  };

  it 'ends the root span of a completed response with its status' => sub {
    my $url      = $t->ua->server->nb_url;
    my $response = '';
    Mojo::IOLoop->client(
      { address => $url->host, port => $url->port },
      sub ($loop, $error, $stream) {
        $stream->on(read => sub ($stream, $bytes) { $response .= $bytes });
        $stream->write("GET /pong HTTP/1.1\x0d\x0aHost: localhost\x0d\x0a"
            . "Connection: close\x0d\x0a\x0d\x0a");
      }
    );
    Mojo::IOLoop->one_tick while !$http->requests->@* || $response !~ /pong/;

    is_deeply [$response =~ /(pong)\z/,
      root_spans($http->requests)->[0]{status}],
      ['pong', 'ok'];
  };

  it 'keeps data set in callbacks in their request' => sub {
    $t->get_ok('/async-user')->status_is(HTTP_OK);
    $t->get_ok('/')->status_is(HTTP_OK);

    my ($event)
      = grep { ref $_->{body} && ($_->{body}{message} // '') eq 'hello' }
      $http->requests->@*;
    is_deeply [defined $event, exists $event->{body}{user}], [1, ''];
  };

  it 'keeps the data of concurrent requests apart' => sub {
    my @bodies;
    Mojo::Promise->all(map { $t->ua->get_p("/interleaved/$_") } qw(a b))
      ->then(sub (@txs) {
        @bodies = map { $_->[0]->res->body } @txs;
      })->wait;
    $t->get_ok('/adds-breadcrumb')->status_is(HTTP_OK);

    my %events = map { ($_->{message} => $_) }
      grep { ref $_ && $_->{message} } map { $_->{body} } $http->requests->@*;
    my $summary = sub ($event) {
      return {
        breadcrumbs => $event->{breadcrumbs}{values},
        contexts    => $event->{contexts}{request},
        tags        => $event->{tags},
        user        => $event->{user},
      };
    };

    my $ping = crumb(
      type     => 'http',
      category => 'http',
      level    => 'info',
      data     => {
        url                         => '/pong',
        'http.request.method'       => 'GET',
        'http.response.status_code' => HTTP_OK,
        'http.response.body.size'   => 4,
      }
    );
    is_matching [
      \@bodies, map { $summary->($events{$_}) } 'done a',
      'done b', 'hello'
      ],
      [
        [qw(a b)],
        map({ {
            breadcrumbs => [
              crumb(category => 'hook', message => "/interleaved/$_"),
              crumb(message  => "timer $_"),
              $ping,
              crumb(message => "promise $_"),
              $ping,
            ],
            contexts => { id   => $_ },
            tags     => { step => "timer $_" },
            user     => { id   => $_ },
        } } qw(a b)),
        {
          breadcrumbs => $adds_breadcrumb,
          contexts    => undef,
          tags        => undef,
          user        => undef,
        }
      ];
  };

  it 'runs callbacks in the request scope with sentry->run_in_scope' => sub {
    $t->get_ok('/helper-scope')->status_is(HTTP_OK);

    my $event = $http->requests->[0]{body};
    is_deeply [
      $event->@{qw(message)}, $event->{tags}{from},
      $event->{request}{method}
      ],
      ['in callback', 'callback', 'GET'];
  };

  it 'collects the request data once per request' => sub {
    my $bodies
      = spy('Sentry::Instrumentation::Web::RequestData::Mojo', 'body');

    $t->get_ok('/')->status_is(HTTP_OK);
    Mojo::IOLoop->one_tick while $http->requests->@* < 2;

    my ($root) = root_spans($http->requests)->@*;
    is_deeply [scalar $bodies->calls->@*,
      $root->{attributes}{'http.request.method'}],
      [1, 'GET'];
  };

  it 'does not carry a span of the process scopes into requests' => sub {
    my $stale = Sentry::Tracing::Span->new(
      trace_id            => 'stale',
      propagation_context =>
        Sentry::Internal::Tracing::PropagationContext->new
    );
    $_->set_span($stale)
      for Sentry::SDK->get_isolation_scope, Sentry::SDK->get_current_scope;

    $t->get_ok('/hook-dies')->status_is(HTTP_INTERNAL_SERVER_ERROR);
    $_->set_span(undef)
      for Sentry::SDK->get_isolation_scope, Sentry::SDK->get_current_scope;

    my $event = $http->requests->[0]{body};
    isnt + ($event->{contexts}{trace} // {})->{trace_id}, 'stale';
  };

  it 'does not carry the last event id of the process into requests' => sub {
    Sentry::SDK->get_isolation_scope->last_event_id('of the process');
    $t->get_ok('/last-event-id');
    Sentry::SDK->get_isolation_scope->last_event_id(undef);

    $t->content_is('none');
  };

  it 'takes the home of the application as project root' => sub {
    $t->get_ok('/');

    is(Sentry::SDK->get_client->get_options->{project_root},
      $t->app->home->to_string);
  };

  # In a new process, as an application initializes the SDK at startup
  it 'keeps a client the application initialized itself' => sub {
    my $code = <<~'PERL';
      use Mojolicious::Lite;
      Sentry::SDK->init({ dsn => 'https://key@example.com/1', release => 'own',
        auto_session_tracking => 0 });
      plugin 'SentrySDK';
      print Sentry::SDK->get_client->get_options->{release} // 'none';
      PERL
    open my $child, '-|', $^X, (map {"-I$_"} grep { !ref } @INC),
      '-MSentry::SDK', '-e', $code
      or die "Cannot run perl: $!";
    my $release = do { local $/; <$child> };
    close $child;

    is_deeply [$release, $?], ['own', 0];
  };

  it 'works without a DSN' => sub {
    Sentry::SDK->init({});    # no client of an earlier application to keep
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };

    Test::Mojo->new('MyAppWithoutDsn')
      ->get_ok('/')
      ->status_is(HTTP_OK)
      ->content_is('ok');

    is_deeply \@warnings, [];
  };
};

runtests;
