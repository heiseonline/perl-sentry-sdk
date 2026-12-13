use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;

use Local::Scopes qw(fresh_scopes);
use CGI ();
use Scalar::Util qw(refaddr);
use Sentry::Internal::Client::Cores ();
use Sentry::Options;
use Sentry::Internal::DataCategory;
use Sentry::Internal::Runtime;
use Sentry::Internal::TransactionSource;
use Sentry::Internal::Transport::ClientReports qw(BEFORE_SEND);
use Sentry::Scope;
use Sentry::Scope::Context;
use Sentry::Internal::JSON qw(json_false json_true);
use Sentry::SDK;
use Sentry::Test;
use Sentry::Test::Clock;
use Sentry::Test::Ids;
use Sentry::Transport::Memory;
use Sentry::Instrumentation::Web::Request;
use Sentry::Internal::Process ();

{
  package My::CgiApp;
  use Sentry::Internal::Base 'CGI::Application';

  use CGI::Application::Plugin::Sentry;

  sub cgiapp_init($self) {
    $self->param(sentry_options => {
      dsn => 'https://key@example.com/1',
      release => 'app@1',
    });
  }

  sub setup($self) {
    $self->run_modes(start => sub { die "Something failed\n" });
  }
}

sub serve_request($cb = sub {}) {
  Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
    my $request = Sentry::Instrumentation::Web::Request->begin(
      name => 'GET /',
      source => Sentry::Internal::TransactionSource::URL,
    );
    $cb->();
    $request->finish(200);
    $request->release;
  });
  return;
}

sub run_cgi_app() {
  local $ENV{REQUEST_METHOD} = 'GET';
  local $ENV{CGI_APP_RETURN_ONLY} = 1;
  CGI::initialize_globals();
  eval { My::CgiApp->new->run }; # dies with the error it reported
  return;
}

# By address: the client of the global scope is the application's
# again, not the one it had before
sub scopes_in_effect() {
  return [
    map { refaddr(Sentry::Scope->$_) } qw(
      get_global_scope get_isolation_scope get_current_scope
    ),
  ];
}

sub tags_in_effect() {
  return [
    map { +{ Sentry::Scope->$_->tags->%* } } qw(
      get_global_scope get_isolation_scope get_current_scope
    ),
  ];
}

describe 'Sentry::Test' => sub {
  before each => sub {
    Sentry::Test->stop;
    Sentry::SDK->init; # as if the application never initialized
    fresh_scopes();
  };

  after all => sub { Sentry::Test->stop };

  it 'captures for an init after it, without DSN' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->init({ release => 'app@1' });
    Sentry::SDK->capture_message('hello');

    is_deeply [map { [$_->{message}, $_->{release}] } $sentry->events->@*],
      [['hello', 'app@1']];
  };

  it 'captures for the client of an init before it, with its options' => sub {
    my $app_transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $app_transport, release => 'app@1' });
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');

    is_deeply
      [
        [map { [$_->{message}, $_->{release}] } $sentry->events->@*],
        $app_transport->envelopes,
      ],
      [[['hello', 'app@1']], []];
  };

  it 'captures without any init of the application' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');

    is_deeply [map { $_->{message} } $sentry->events->@*], ['hello'];
  };

  it 'captures although the application turns the SDK off' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->init({ dsn => '' });
    Sentry::SDK->capture_message('hello');

    is_deeply [map { $_->{message} } $sentry->events->@*], ['hello'];
  };

  it 'makes its options win over those of the application' => sub {
    my $sentry = Sentry::Test->start({ release => 'test@1' });
    Sentry::SDK->init({
      release => 'app@1',
      transport => 'Sentry::Transport::Memory',
    });
    Sentry::SDK->capture_message('hello');

    is_deeply
      [
        [map { $_->{release} } $sentry->events->@*],
        Sentry::Internal::Client::Cores->current->transport ==
          $sentry->transport,
      ],
      [['test@1'], !!1];
  };

  it 'keeps errors and spans apart' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $root = Sentry::SDK->start_span({ name => 'job' });
    Sentry::SDK->start_span({ name => 'query' })->end;
    Sentry::SDK->capture_message('first');
    Sentry::SDK->capture_exception("second\n");
    $root->end;

    is_deeply
      [
        [
          map {
            $_->{message} // thrown_exception($_)->{value}
          } $sentry->events->@*,
        ],
        [map { $_->{name} } $sentry->spans->@*],
        [map { $_->{name} } $sentry->root_spans->@*],
        thrown_exception($sentry->last_event)->{value},
        [map { [map { $_->type } $_->items->@*] } $sentry->envelopes->@*],
      ],
      [
        ['first', 'second'],
        ['query', 'job'],
        ['job'],
        'second',
        [['event'], ['event'], ['span']],
      ];
  };

  it 'shows logs, metrics, feedback and attachments' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->logger->info('Order %s placed', [42]);
    Sentry::SDK->metrics->count('order.placed', 2, { unit => 'order' });
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->add_attachment({ bytes => 'state', filename => 'state.txt' });
      Sentry::SDK->capture_message('failed');
    });
    Sentry::SDK->capture_feedback(
      { message => 'Broken' },
      { attachments => [{ bytes => 'png', filename => 'screen.png' }] },
    );

    is_deeply
      [
        [map { [$_->@{qw(level body)}] } $sentry->logs->@*],
        [map { [$_->@{qw(type name value unit)}] } $sentry->metrics->@*],
        [map { $_->{contexts}{feedback}{message} } $sentry->feedback->@*],
        $sentry->attachments($sentry->last_event),
        $sentry->attachments($sentry->feedback->[0]),
        $sentry->attachments({}),
      ],
      [
        [[info => 'Order 42 placed']],
        [[counter => 'order.placed', 2, 'order']],
        ['Broken'],
        [
          {
            filename => 'state.txt',
            content_type => 'text/plain',
            bytes => 'state',
          },
        ],
        [
          {
            filename => 'screen.png',
            content_type => 'image/png',
            bytes => 'png',
          },
        ],
        [],
      ];
  };

  it 'shows what was discarded' => sub {
    my $sentry = Sentry::Test->start({ before_send => sub { undef } });
    Sentry::SDK->capture_message('hello');

    is_deeply [$sentry->events, $sentry->discarded_events],
      [[], [{ reason => 'before_send', category => 'error', quantity => 1 }]];
  };

  it 'forgets what it captured on clear' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');
    $sentry->transport->record_lost_event(
      BEFORE_SEND,
      Sentry::Internal::DataCategory::ERROR,
    );
    $sentry->clear;

    is_deeply
      [
        $sentry->envelopes,
        $sentry->events,
        $sentry->spans,
        $sentry->discarded_events,
        $sentry->last_event,
      ],
      [[], [], [], [], undef];
  };

  it 'keeps its callbacks over the requests of a CGI::Application' => sub {
    my $sentry = Sentry::Test->start({
      before_send => sub ($event, $) { +{ $event->%*, tags => { test => 1 } } },
    });
    run_cgi_app() for 1 .. 2;

    is_deeply [map { [$_->{release}, $_->{tags}] } $sentry->events->@*],
      [(['app@1', { test => 1 }]) x 2];
  };

  it 'captures for Sentry::SDK::Auto loaded before' => sub {
    require Sentry::SDK::Auto;
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');

    is_deeply [map { $_->{message} } $sentry->events->@*], ['hello'];
  };

  it 'stops capturing, back to the options of the application' => sub {
    my $app_transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $app_transport });
    my $sentry = Sentry::Test->start;
    Sentry::Test->stop;
    Sentry::SDK->capture_message('hello');

    is_deeply
      [$sentry->events, [map { $_->{message} } $app_transport->events->@*]],
      [[], ['hello']];
  };

  describe 'shows' => sub {
    my ($clock, $ids);

    # Frozen before start: the program's session starts then. A program
    # that served requests (here: of the tests before) has none.
    before each => sub {
      Sentry::Internal::Process->reset_for_tests;
      $clock = Sentry::Test::Clock->freeze(1_767_225_600);
      $ids = Sentry::Test::Ids->sequential;
    };

    after each => sub {
      $clock->unfreeze;
      $ids->restore;
    };

    it 'the check-ins sent' => sub {
      my $sentry = Sentry::Test->start({ release => 'shop@1' });
      Sentry::SDK->monitor(nightly => sub { $clock->advance(42) });

      my %check_in = (
        check_in_id => Sentry::Test::Ids->check_in_id(1),
        monitor_slug => 'nightly',
        release => 'shop@1',
        environment => 'production',
        contexts => { trace => { trace_id => Sentry::Test::Ids->trace_id(1) } },
      );
      is_deeply $sentry->check_ins, [
        { %check_in, status => 'in_progress' },
        { %check_in, status => 'ok', duration => 42 },
      ];
    };

    it 'the session of the program once it ended' => sub {
      my $sentry = Sentry::Test->start({ release => 'shop@1' });
      my $before = $sentry->sessions;
      $clock->advance(3);
      Sentry::SDK->capture_exception("failed\n");
      Sentry::SDK->close;

      is_deeply [$before, $sentry->sessions, $sentry->session_aggregates],
        [
          [],
          [
            {
              sid => Sentry::Test::Ids->session_id(1),
              init => json_true,
              started => '2026-01-01T00:00:00.000Z',
              timestamp => '2026-01-01T00:00:03.000Z',
              duration => 3,
              status => 'exited',
              errors => 1,
              attrs => { release => 'shop@1', environment => 'production' },
            },
          ],
          [],
        ];
    };

    it 'the counts of request sessions, once due' => sub {
      my $sentry = Sentry::Test->start({ release => 'shop@1' });
      serve_request();
      serve_request(sub { Sentry::SDK->capture_exception("failed\n") });
      my $before = $sentry->session_aggregates;
      $clock->advance(60)->run_due;

      is_deeply [$before, $sentry->session_aggregates, $sentry->sessions],
        [
          [],
          [
            {
              attrs => { release => 'shop@1', environment => 'production' },
              aggregates => [
                {
                  started => '2026-01-01T00:00:00.000Z',
                  exited => 1,
                  errored => 1,
                },
              ],
            },
          ],
          [],
        ];
    };
  };

  it 'shows the exceptions of an event, of the last one by default' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_exception("first\n");
    Sentry::SDK->capture_message('a message');
    my $first = $sentry->events->[0];

    is_deeply
      [
        [map { [$_->@{qw(type value)}] } $sentry->exceptions($first)->@*],
        $sentry->exceptions,
        $sentry->exceptions(undef),
        $sentry->exceptions({ exception => 'not a hash' }),
        eval {
          $sentry->exceptions('an event');
          1;
        }
          ? undef
          : $@ =~ s/ at .*//sr,
      ],
      [[[Error => 'first']], [], [], [], 'exceptions needs an event (a hash)'];
  };

  it 'shows the last root span' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $before = $sentry->last_root_span;
    Sentry::SDK->start_span({ name => $_ })->end for qw(first second);

    is_deeply [$before, $sentry->last_root_span->{name}], [undef, 'second'];
  };

  it 'starts afresh on reset: scopes, client and capture' => sub {
    my $sentry = Sentry::Test->start({ release => 'test@1' });
    Sentry::SDK->set_tag(case => 'first');
    Sentry::SDK->add_breadcrumb({ message => 'first case' });
    my $client = Sentry::SDK->get_client;
    Sentry::SDK->capture_message('first');
    my $returned = $sentry->reset;
    Sentry::SDK->capture_message('second');

    is_deeply
      [
        $returned == $sentry,
        Sentry::SDK->get_client != $client,
        [
          map {
            [$_->@{qw(message release tags)}, $_->{breadcrumbs} // []]
          } $sentry->events->@*,
        ],
      ],
      [!!1, !!1, [['second', 'test@1', undef, []]]];
  };

  describe 'run' => sub {
    it 'runs a case of its own and keeps what it captured' => sub {
      my $sentry = Sentry::Test->run({}, sub ($sentry) {
        Sentry::SDK->set_tag(case => 1);
        Sentry::SDK->logger->info('held by the client');
        Sentry::SDK->capture_message('hello');
      });
      Sentry::SDK->capture_message('after the case');

      is_deeply
        [
          [map { [$_->@{qw(message tags)}] } $sentry->events->@*],
          [map { $_->{body} } $sentry->transport->logs->@*],
        ],
        [[['hello', { case => 1 }]], ['held by the client']];
    };

    it 'leaves $@ of its caller as it was' => sub {
      local $@ = "the caller's\n";
      Sentry::Test->run({}, sub ($) { die "the case's\n" if !$@ });
      is $@, "the caller's\n";
    };

    describe 'the scopes before the case' => sub {
      my $before;

      before each => sub {
        Sentry::Scope->get_global_scope->set_tag(global => 1);
        Sentry::SDK->set_tag(isolation => 1);
        $before = scopes_in_effect();
      };

      it 'are not the case\'s, and are in effect again after it' => sub {
        my $inside;
        Sentry::Test->run({}, sub ($) {
          $inside = tags_in_effect();
          Sentry::SDK->set_tag(case => 1);
        });

        is_deeply [$inside, scopes_in_effect(), tags_in_effect()],
          [[{}, {}, {}], $before, [{ global => 1 }, { isolation => 1 }, {}]];
      };

      it 'are in effect again after a case that dies' => sub {
        eval { Sentry::Test->run({}, sub ($) { die "case failed\n" }) };

        is_deeply scopes_in_effect(), $before;
      };

      it 'are in effect again after a case that reset' => sub {
        Sentry::Test->run({}, sub ($sentry) { $sentry->reset });

        is_deeply scopes_in_effect(), $before;
      };

      it 'are in effect again after nested cases' => sub {
        my $outer;
        Sentry::Test->run({}, sub ($) {
          $outer = scopes_in_effect();
          Sentry::Test->run({}, sub ($) {});
          $outer = [$outer, scopes_in_effect()];
        });

        is_deeply [$outer->[0], scopes_in_effect()], [$outer->[1], $before];
      };

      it 'are in effect again after a case that left others in effect' => sub {
        my $context = Sentry::Scope::Context->active->clone;
        my @after = map {
          my $leave = $_;
          Sentry::Test->run({}, sub ($) { $leave->() });
          scopes_in_effect();
        } sub { Sentry::Scope::Context->enter($context) },
          sub { Sentry::Scope::Context->swap($context) };

        is_deeply \@after, [$before, $before];
      };

      it 'get a client of the application again' => sub {
        Sentry::SDK->init({
          transport => Sentry::Transport::Memory->new,
          release => 'app@1',
        });
        my $inside;
        Sentry::Test->run({ release => 'case@1' }, sub ($) {
          $inside = Sentry::SDK->get_client;
        });
        my $after = Sentry::SDK->get_client;

        is_deeply
          [
            map { $_->get_options->{release} }
              $inside,
              $after,
              Sentry::Scope->get_global_scope->client,
          ],
          [qw(case@1 app@1 app@1)];
      };
    };

    it 'cleans up after a case that dies, and dies with it' => sub {
      my $sentry;
      my $died =
        !eval {
          Sentry::Test->run({}, sub ($s) {
            $sentry = $s;
            Sentry::SDK->set_tag(case => 1);
            die "case failed\n";
          });
          1;
        };
      my $error = $@;
      Sentry::SDK->capture_message('after the case');

      is_deeply [$died, $error, $sentry->events], [!!1, "case failed\n", []];
    };

    it 'needs options and a code reference' => sub {
      my @errors = map {
        my @args = $_->@*;
        eval {
          Sentry::Test->run(@args);
          1;
        }
          ? undef
          : $@ =~ s/ at .*//sr;
      } [undef, sub {}], [{}, 'code'];

      is_deeply \@errors, [
        ('run needs a hash of options and a code reference') x 2,
      ];
    };
  };

  it 'captures afresh when started again' => sub {
    my $first = Sentry::Test->start;
    Sentry::SDK->capture_message('first');
    my $second = Sentry::Test->start;
    Sentry::SDK->capture_message('second');

    is_deeply [map { [map { $_->{message} } $_->events->@*] } $first, $second],
      [['first'], ['second']];
  };
};

runtests;
