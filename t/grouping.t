use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(throw_frames throw_frame);
use Local::Spec;

use Sentry::Internal::Stacktrace ();

use Fixture::Grouping::App;
use Local::Mock qw(spy);
use Sentry::SDK;
use Sentry::Test;

# Sentry groups the frames of perl by module (or file) and function, never
# by line or code: errors of different code of a subroutine, or of
# different anonymous subroutines, would be one issue. The SDK extends the
# fingerprint by the code of the frames, as Sentry does for Python
# (src/sentry/grouping/strategies/newstyle.py of getsentry/sentry).

my $sentry;

sub start (%options) {
  $sentry = Sentry::Test->start({
    dsn                => 'https://key@example.com/1',
    project_root       => "$FindBin::RealBin/lib/Fixture/Grouping",
    in_app_exclude     => ['main'],    # the test, run by a relative name
    traces_sample_rate => 0,
    %options,
  });
  return;
}

sub fingerprints () {
  return [map { $_->{fingerprint} } $sentry->events->@*];
}

# The function of the innermost frame of each error
sub functions () {
  return [map { throw_frame($_)->{function} } $sentry->events->@*];
}

*My::Controller::hello = sub ($c) { $c->render(text => 'hi') };

sub has_mojolicious () {
  return eval { require Mojolicious; require Test::Mojo; 1 };
}

describe 'Grouping' => sub {
  before each => sub { start() };
  after each => sub { Sentry::Test->stop };

  it 'tells anonymous subroutines apart by their code' => sub {
    Fixture::Grouping::App::anonymous_subs();

    is_deeply fingerprints(),
      [
        [
          '{{ default }}',
          'eval { $_->(); 1 } or capture($@) for $order, $payment;',
          'my $order = sub { die "order failed\n" };',
        ],
        [
          '{{ default }}',
          'eval { $_->(); 1 } or capture($@) for $order, $payment;',
          'my $payment = sub { die "payment failed\n" };',
        ],
      ];
  };

  it 'tells blocks of Try::Tiny apart by their code' => sub {
    Fixture::Grouping::App::try_blocks();

    my $order   = 'try { die "order failed\n" } catch { capture($_) };';
    my $payment = 'try { die "payment failed\n" } catch { capture($_) };';
    is_deeply fingerprints(),
      [['{{ default }}', $order, $order],
        ['{{ default }}', $payment, $payment]];
  };

  it 'tells callbacks of Mojo::Promise apart by their code' => sub {
    return pass 'Mojolicious is not installed' if !has_mojolicious();
    Fixture::Grouping::App::promise_callbacks();

    my $outer = '$_->catch(\&capture)->wait for $order, $payment;';
    is_deeply fingerprints(),
      [
        [
          '{{ default }}',
          $outer,
          'my $order = Mojo::Promise->resolve->then(sub { die "order failed\n" });'
        ],
        [
          '{{ default }}',
          $outer,
          'my $payment = Mojo::Promise->resolve->then(sub { die "payment failed\n" });'
        ],
      ];
  };

  it 'tells callbacks of AnyEvent apart by their code' => sub {
    return pass 'AnyEvent is not installed' if !eval { require AnyEvent; 1 };
    Fixture::Grouping::App::anyevent_callbacks();

    my @outer = ('$done->recv;', 'eval { $callback->(); 1 } or capture($@);');
    is_deeply fingerprints(),
      [
        ['{{ default }}', @outer, 'my $order = sub { die "order failed\n" };'],
        [
          '{{ default }}',
          @outer, 'my $payment = sub { die "payment failed\n" };'
        ],
      ];
  };

  # Like the source lines of the event
  it 'masks secrets in the lines' => sub {
    Fixture::Grouping::App::hard_coded_secret();

    is_deeply fingerprints(),
      [[
        '{{ default }}',
        q{eval { connect_to(password => '[Filtered]'); 1 } or capture($@);},
        'sub connect_to (%credentials) { die "refused\n" }',
      ]];
  };

  it 'leaves a fingerprint of the application alone' => sub {
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->set_fingerprint(['expired']);
      Fixture::Grouping::App::anonymous_subs();
    });

    is_deeply fingerprints(), [['expired'], ['expired']];
  };

  it 'can be left to Sentry' => sub {
    start(group_by_context_line => 0);
    Fixture::Grouping::App::anonymous_subs();

    is_deeply fingerprints(), [undef, undef];
  };

  it 'tells messages apart by the code they were captured at' => sub {
    start(attach_stacktrace => 1);
    Fixture::Grouping::App::message();

    is_deeply fingerprints(),
      [['{{ default }}', q{Sentry::SDK->capture_message('stock low');}]];
  };

  it 'leaves messages without stack trace alone' => sub {
    Fixture::Grouping::App::message();

    is_deeply fingerprints(), [undef];
  };

  it 'leaves the fingerprint to before_send' => sub {
    start(
      before_send => sub ($event, $) {
        $event->{fingerprint} = ['mine'];
        return $event;
      }
    );
    Fixture::Grouping::App::anonymous_subs();

    is_deeply fingerprints(), [['mine'], ['mine']];
  };

  # E.g. to keep the source code to itself
  it 'takes the source lines before_send leaves' => sub {
    start(
      before_send => sub ($event, $) {
        delete $_->{context_line} for throw_frames($event)->@*;
        return $event;
      }
    );
    Fixture::Grouping::App::anonymous_subs();

    is_deeply fingerprints(), [undef, undef];
  };

  it 'leaves events of other types alone' => sub {
    my %transaction = (
      type    => 'transaction',
      threads => {
        values => [{
          current    => 1,
          stacktrace => { frames => [{ in_app => 1, context_line => 'x' }] }
        }]
      },
    );

    Sentry::SDK->capture_event(\%transaction);

    is_deeply fingerprints(), [undef];
  };

  describe 'of a Mojolicious application' => sub {
    my $t;

    before each => sub {
      return if !has_mojolicious();
      $t = Test::Mojo->new(Fixture::Grouping::App::mojolicious_app());
    };

    it 'tells route callbacks apart by their code' => sub {
      return pass 'Mojolicious is not installed' if !has_mojolicious();
      $t->get_ok('/orders/7')->status_is(500);
      $t->get_ok('/payments')->status_is(500);

      is_deeply fingerprints(),
        [
          [
            '{{ default }}',
            q{$r->get('/orders/:id' => sub ($c) { die "order failed\n" });},
          ],
          [
            '{{ default }}',
            q{$r->any('/payments' => sub ($c) { die "payment failed\n" });}
          ],
        ];
    };

    # Templates of the same file name in different directories, too
    it 'tells templates apart by their code' => sub {
      return pass 'Mojolicious is not installed' if !has_mojolicious();
      $t->get_ok("/$_/coupon")->status_is(500) for qw(account shop);
      is_deeply [
        fingerprints(),
        [map { throw_frame($_)->{module} } $sentry->events->@*]
        ],
        [
          [
            [
              '{{ default }}',
              q{$r->get('/account/coupon' => sub ($c) { $c->render('account/coupon') });},
              '% die "no account\n";'
            ],
            [
              '{{ default }}',
              q{$r->get('/shop/coupon' => sub ($c) { $c->render('shop/coupon') });},
              '% die "sold out\n";'
            ],
          ],
          ['account/coupon.html.ep', 'shop/coupon.html.ep'],
        ];
    };

    it 'names anonymous route callbacks after their route' => sub {
      return pass 'Mojolicious is not installed' if !has_mojolicious();
      $t->get_ok($_)->status_is(500)
        for qw(/orders/7 /payments /admin/users /old /older);
      $t->post_ok('/checkout')->status_is(500);

      is_deeply functions(),
        [
          map {"Fixture::Grouping::App::$_"} 'GET /orders/:id',
          'ANY /payments',
          'GET /admin/users',
          'GET /old', 'GET /old', '_checkout',
        ];
    };

    # E.g. a method installed as anonymous sub: no route to name it after
    it 'looks for other anonymous actions once' => sub {
      return pass 'Mojolicious is not installed' if !has_mojolicious();
      @My::Controller::ISA = ('Mojolicious::Controller');
      my $app = Mojolicious->new;
      $app->log->level('fatal');
      $app->plugin('SentrySDK');
      $app->routes->namespaces(['My']);
      $app->routes->get('/hello')->to('controller#hello');
      my $named = spy('Sentry::Internal::Stacktrace', 'name_anonymous_sub');
      my $t     = Test::Mojo->new($app);
      $t->get_ok('/hello')->content_is('hi');
      my $first = scalar $named->calls->@*;
      $t->get_ok('/hello')->content_is('hi') for 1 .. 2;

      is_deeply [
        $first > 0 && scalar $named->calls->@* == $first,
        Sub::Util::subname(\&My::Controller::hello)
        ],
        [!!1, 'main::__ANON__'];
    };

    # For the SDK's frames only: the application's keep __ANON__
    it 'names callbacks of under after their route' => sub {
      return pass 'Mojolicious is not installed' if !has_mojolicious();
      $t->get_ok('/admin/users')->status_is(500);

      # A frame in the callback, at its statement
      my $app_file = $INC{'Fixture/Grouping/App.pm'};
      my $frames   = Sentry::Internal::Stacktrace->new(
        caller_frames => [
          ['Fixture::Grouping::App', $app_file, 77, 'main::inner'],
          [
            'Mojolicious::Routes', 'Routes.pm',
            1,                     'Fixture::Grouping::App::__ANON__'
          ],
        ]
      )->frames;
      my ($under)
        = grep { $_->to_string eq '/admin' } $t->app->routes->children->@*;

      is_deeply [Sub::Util::subname($under->to->{cb}),
        $frames->[-1]->function],
        [
          'Fixture::Grouping::App::__ANON__',
          'Fixture::Grouping::App::ANY /admin'
        ];
    };
  };
};

runtests;
