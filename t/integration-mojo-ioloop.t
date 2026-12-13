use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Fixture::MojoIOLoop;
use Local::Capture qw(stderr_of);
use Local::Event qw(thrown_exception throw_frame);
use Local::HttpServer;
use Local::Mock qw(hide spy stub);
use Local::Scopes qw(fresh_scopes);
use Mock::Sentry::Delivery;
use Mock::Sentry::Transport::HTTP;
use Mojo::Exception;
use Mojo::IOLoop;
use Mojo::IOLoop::Subprocess;
use Mojo::JSON qw(false true);
use Mojo::Promise;
use Time::HiRes qw(time);
use Mojo::UserAgent;
use Mojolicious::Lite ();
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::DSN;
use Sentry::Integration::DieHandler;
use Sentry::Integration::MojoIOLoop;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Scope;
use Sentry::Transport::Http;
use Sentry::Internal::Transport::Delivery::Mojo;
use Sentry::Internal::Transport::Queue;
use Sentry::Internal::Process ();

my $integration = Sentry::Integration::MojoIOLoop->new;
$integration->setup_once;

# The tag "unit" of the isolation scope in effect, e.g. in a callback
sub unit() {
  Sentry::Scope->get_isolation_scope->tags->{unit} // 'process';
}

# Runs the loop until $done returns true, or 5 seconds passed
sub run_loop_until($done) {
  my $deadline = time + 5;
  my $timeout = Mojo::IOLoop->timer(5 => sub {}); # wakes the loop up
  Mojo::IOLoop->one_tick while !$done->() && time < $deadline;
  Mojo::IOLoop->remove($timeout);
  return;
}

# Registers $count callbacks via $register inside a unit of work and returns
# the units they ran in, and the one in effect afterwards
sub seen_by_callbacks($count, $register) {
  my @seen;
  my $record = sub (@) { push @seen, unit };
  Sentry::Scope->with_isolation_scope(sub ($scope) {
    $scope->set_tag(unit => 'registered');
    $register->($record);
  });

  run_loop_until(sub { @seen >= $count });
  return [@seen, unit];
}

# The parts of the sent events about the exception and where it happened
sub exceptions_sent($transport) {
  return [
    map {
      my $event = $_;
      {
        exception => [
          map {
            +{ $_->%{qw(type value mechanism)} }
          } $event->{exception}{values}->@*,
        ],
        level => $event->{level},
        tags => $event->{tags},
      };
    } $transport->events_sent->@*,
  ];
}

# What exceptions_sent has for one exception per event, of level error
sub errors(@exceptions) {
  return [
    map { +{ exception => [$_], level => 'error', tags => undef } } @exceptions,
  ];
}

# Mojo::IOLoop still warns about errors of callbacks
sub quietly($code) {
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  $code->();
  return \@warnings;
}

describe 'Sentry::Integration::MojoIOLoop' => sub {
  my $transport;

  before each => sub {
    fresh_scopes();
    $transport = Mock::Sentry::Transport::HTTP->new;
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(transport => $transport, options => {
        integrations => [$integration],
      }),
    );
  };

  after each => sub { fresh_scopes() };

  describe 'runs callbacks in the scopes they were registered in:' => sub {
    it 'then, catch and finally of promises' => sub {
      is_deeply
        seen_by_callbacks(4, sub ($record) {
          my $resolved = Mojo::Promise->new;
          my $rejected = Mojo::Promise->new;
          $resolved->then($record)->finally($record);
          $rejected->catch($record);
          $rejected->then(undef, $record);
          Mojo::IOLoop->next_tick(sub {
            Sentry::Scope->use_scopes(
              Sentry::Scope->new,
              Sentry::Scope->new,
              sub {
                $resolved->resolve;
                $rejected->reject('no');
              },
            );
          });
        }),
        [('registered') x 4, 'process'];
    };

    it 'binding the callbacks of promises once, when registered' => sub {
      my $promise = Mojo::Promise->new;
      my $settled = 0;
      $promise->then(sub (@) { $settled++ })->then(sub (@) { $settled++ });

      my $bind_scopes = spy('Sentry::Scope', 'bind_scopes');
      $promise->resolve;
      Mojo::IOLoop->one_tick while $settled < 2;

      is_deeply [$settled, $bind_scopes->calls], [2, []];
    };

    it 'not once the process exits, neither those of promises' => sub {
      my @ran;
      my $promise = Mojo::Promise->new;
      $promise->then(sub (@) { push @ran, 'then' });
      Mojo::IOLoop->timer(0 => sub { push @ran, 'timer' });

      stub('Sentry::Internal::AtExit', 'is_exiting', sub { 1 });
      $promise->resolve;
      Mojo::IOLoop->one_tick for 1 .. 3;

      is_deeply \@ran, [];
    };

    # Sentry::Internal::Transport::Delivery::Mojo pauses on them before a
    # retry, also while the SDK sends at exit
    it 'but the timers of the SDK, before retrying a request' => sub {
      my @ran;
      Sentry::Internal::Transport::Delivery::Mojo->new->retry_timer(0 => sub {
        push @ran, 'retry';
      });

      stub('Sentry::Internal::AtExit', 'is_exiting', sub { 1 });
      Mojo::IOLoop->one_tick for 1 .. 3;

      is_deeply \@ran, ['retry'];
    };

    it 'timers, recurring timers and next ticks of the loop' => sub {
      my $loop = Mojo::IOLoop->singleton;
      is_deeply
        seen_by_callbacks(5, sub ($record) {
          Mojo::IOLoop->timer(0 => $record);
          $loop->timer(0 => $record);
          Mojo::IOLoop->next_tick($record);
          $loop->next_tick($record);
          my $id;
          $id = Mojo::IOLoop->recurring(0 => sub {
            $record->();
            Mojo::IOLoop->remove($id);
          });
        }),
        [('registered') x 5, 'process'];
    };

    it 'callbacks of non-blocking requests' => sub {
      my $app = Mojolicious::Lite->new;
      $app->log->level('fatal');
      $app->routes->get('/' => sub ($c) { $c->render(text => 'ok') });
      my $ua = Mojo::UserAgent->new;
      $ua->server->app($app);

      is_deeply
        seen_by_callbacks(1, sub ($record) { $ua->get('/' => $record) }),
        ['registered', 'process'];
    };
  };

  it 'keeps data set in a callback in the scopes of its unit of work' => sub {
    my $isolation;
    Sentry::Scope->with_isolation_scope(sub ($scope) {
      $isolation = $scope;
      Mojo::IOLoop->timer(0 => sub {
        Sentry::Scope->get_isolation_scope->set_user({
          id => 'in callback',
        });
      });
    });
    Mojo::IOLoop->one_tick;

    is_deeply [$isolation->user, Sentry::Scope->get_isolation_scope->user],
      [{ id => 'in callback' }, undef];
  };

  it 'restores the scopes when a callback dies' => sub {
    my ($error, $unit_in_callback);
    Sentry::Scope->with_isolation_scope(sub ($scope) {
      $scope->set_tag(unit => 'registered');
      Mojo::Promise->resolve->then(sub {
        $unit_in_callback = unit;
        die "in callback\n";
      })->catch(sub ($e) { $error = $e });
    });
    run_loop_until(sub { defined $error });

    is_deeply [$unit_in_callback, $error, unit],
      ['registered', "in callback\n", 'process'];
  };

  it 'passes arguments and results of callbacks' => sub {
    my @results;
    Mojo::Promise->resolve(1, 2)->then(sub (@args) {
      return map { $_ * 2 } @args;
    })->then(sub (@args) { @results = @args });
    Mojo::IOLoop->one_tick for 1 .. 3;

    is_deeply \@results, [2, 4];
  };

  it 'leaves callbacks alone with async_context disabled' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        integrations => [
          Sentry::Integration::MojoIOLoop->new(async_context => 0),
        ],
      }),
    );

    is_deeply
      seen_by_callbacks(1, sub ($record) { Mojo::IOLoop->next_tick($record) }),
      ['process', 'process'];
  };

  it 'leaves callbacks alone when the client does not use it' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => { default_integrations => 0 }),
    );

    is_deeply
      seen_by_callbacks(1, sub ($record) { Mojo::IOLoop->next_tick($record) }),
      ['process', 'process'];
  };

  describe 'captures exceptions of callbacks the loop runs' => sub {
    my $unhandled = { type => 'auto.function.mojo_reactor', handled => false };

    it 'in the scopes of the callback, keeping exception objects' => sub {
      Sentry::Scope->with_isolation_scope(sub ($scope) {
        $scope->set_tag(unit => 'registered');
        Mojo::IOLoop->timer(0 => sub { die Mojo::Exception->new('timer') });
      });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      is_deeply exceptions_sent($transport), [
        {
          exception => [
            {
              type => 'Mojo::Exception',
              value => 'timer',
              mechanism => $unhandled,
            },
          ],
          level => 'error',
          tags => { unit => 'registered' },
        },
      ];
    };

    it "running the application's die handler once" => sub {
      my @handled;
      local $SIG{__DIE__} = sub ($message) { push @handled, $message };
      Mojo::IOLoop->timer(0 => sub { die "timer\n" });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      is_deeply [\@handled, exceptions_sent($transport)->[0]{exception}],
        [
          ["timer\n"],
          [{ type => 'Error', value => 'timer', mechanism => $unhandled }],
        ];
    };

    it 'of non-blocking requests' => sub {
      my $app = Mojolicious::Lite->new;
      $app->log->level('fatal');
      $app->routes->get('/' => sub ($c) { $c->render(text => 'ok') });
      my $ua = Mojo::UserAgent->new;
      $ua->server->app($app);

      Sentry::Scope->with_isolation_scope(sub ($scope) {
        $scope->set_tag(unit => 'registered');
        $ua->get('/' => sub (@) { die "response\n" });
      });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      is_deeply exceptions_sent($transport), [
        {
          exception => [
            { type => 'Error', value => 'response', mechanism => $unhandled },
          ],
          level => 'error',
          tags => { unit => 'registered' },
        },
      ];
    };

    it 'of watchers registered with the reactor, without the prefix' => sub {
      Sentry::Scope->get_isolation_scope->set_tag(unit => 'process');
      Mojo::IOLoop->next_tick(sub {}); # subscribes to errors
      Mojo::IOLoop->singleton->reactor->timer(0 => sub { die "reactor\n" });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      is_deeply exceptions_sent($transport), [
        {
          exception => [
            { type => 'Error', value => 'reactor', mechanism => $unhandled },
          ],
          level => 'error',
          tags => { unit => 'process' },
        },
      ];
    };

    # As the reactor reports them: as string, after "I/O watcher failed: "
    it 'of watchers registered with the reactor, keeping objects' => sub {
      Mojo::IOLoop->next_tick(sub {}); # subscribes to errors
      Mojo::IOLoop->singleton->reactor->timer(
        0 => \&Fixture::MojoIOLoop::dies_verbosely,
      );
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      my $event = $transport->events_sent->[0];
      is_deeply
        {
          thrown_exception($event)->%{qw(type value mechanism)},
          throw_frame => { throw_frame($event)->%{qw(function lineno)} },
        },
        {
          type => 'Mojo::Exception',
          value => 'verbose',
          mechanism => $unhandled,
          throw_frame => {
            function => 'Fixture::MojoIOLoop::dies_verbosely',
            lineno => 11,
          },
        };
    };

    # Its stack is that of every error: it would group them all into one
    # issue
    it 'without the stack of the reactor if the throw is unknown' => sub {
      Mojo::IOLoop->next_tick(sub {}); # subscribes to errors
      Mojo::IOLoop->singleton->reactor->timer(0 => sub { die "unknown\n" });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      is_deeply thrown_exception($transport->events_sent->[0]), {
        type => 'Error',
        value => 'unknown',
        mechanism => $unhandled,
      };
    };

    # Mojo::IOLoop subscribes first, to warn
    it 'also if a warn handler resets $@' => sub {
      Mojo::IOLoop->next_tick(sub {}); # subscribes to errors
      Mojo::IOLoop->singleton->reactor->timer(0 => sub {
        die Mojo::Exception->new('object');
      });
      {
        local $SIG{__WARN__} = sub { eval { 1 } };
        run_loop_until(sub { $transport->events_sent->@* });
      }

      is_deeply exceptions_sent($transport), [
        {
          exception => [
            {
              type => 'Mojo::Exception',
              value => 'object',
              mechanism => $unhandled,
            },
          ],
          level => 'error',
          tags => undef,
        },
      ];
    };

    # Mojo::EventEmitter runs through the list of subscribers it had
    it 'without changing the subscribers of the error being emitted' => sub {
      my $loop = Mojo::IOLoop->new;
      my $runs = 0;
      $loop->reactor->on(error => sub (@) {
        $runs++;
        $loop->next_tick(sub {}); # subscribes to errors
      });
      $loop->reactor->timer(0 => sub { die "unseen\n" });
      $loop->reactor->timer(0.01 => sub { die "seen\n" });
      quietly(sub { $loop->one_tick while $runs < 2 });

      is_deeply [$runs, exceptions_sent($transport)],
        [
          2,
          errors({ type => 'Error', value => 'seen', mechanism => $unhandled }),
        ];
    };

    # E.g. one of an exception page, caught before it reached the reactor
    it 'not with the scopes of a failure noted before' => sub {
      Sentry::Scope->with_scope(sub ($scope) {
        $scope->set_tag(unit => 'old');
        Sentry::Integration::MojoIOLoop->note_failure("timeout\n");
      });
      Mojo::IOLoop->timer(0 => sub { die "timeout\n" });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      is_deeply exceptions_sent($transport),
        errors({
          type => 'Error',
          value => 'timeout',
          mechanism => $unhandled,
        });
    };

    it 'unless they were reported already' => sub {
      my $reported = Mojo::Exception->new('reported');
      Sentry::Scope->get_current_scope->capture_exception($reported);
      my $called;
      Mojo::IOLoop->next_tick(sub {}); # subscribes to errors
      Mojo::IOLoop->singleton->reactor->timer(0 => sub { die $reported });
      Mojo::IOLoop->timer(0.01 => sub { $called = 1 });
      quietly(sub { run_loop_until(sub { $called }) });

      is_deeply exceptions_sent($transport), [
        {
          exception => [
            {
              type => 'Mojo::Exception',
              value => 'reported',
              mechanism => { type => 'generic', handled => true },
            },
          ],
          level => 'error',
          tags => undef,
        },
      ];
    };

    # Without the die handler, nothing tells a new throw from the one
    # reported
    it 'but reports an equal message again' => sub {
      Sentry::Scope->get_current_scope->capture_exception("recurring\n");
      Mojo::IOLoop->next_tick(sub {}); # subscribes to errors
      Mojo::IOLoop->singleton->reactor->timer(0 => sub { die "recurring\n" });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* >= 2 }) });

      is_deeply exceptions_sent($transport),
        errors(
          {
            type => 'Error',
            value => 'recurring',
            mechanism => { type => 'generic', handled => true },
          },
          { type => 'Error', value => 'recurring', mechanism => $unhandled },
        );
    };

    it 'but leaves rejected promises to their handlers' => sub {
      my $rejected;
      Mojo::Promise->resolve->then(sub { die "promise\n" })->catch(
        sub ($error) { $rejected = $error },
      );
      run_loop_until(sub { defined $rejected });

      is_deeply [$rejected, $transport->events_sent], ["promise\n", []];
    };

    it 'and still lets Mojo::IOLoop warn about them' => sub {
      Mojo::IOLoop->timer(0 => sub { die "warned\n" });
      my $warnings = quietly(sub {
        run_loop_until(sub { $transport->events_sent->@* });
      });

      is_deeply $warnings, [
        ref(Mojo::IOLoop->singleton->reactor) . ": Timer failed: warned\n",
      ];
    };
  };

  describe 'with a loop of its own' => sub {
    my $loop;

    # Returns the error the loop died of, if it did
    my $run_failing_timer = sub {
      my $sent = $transport->events_sent->@*;
      $loop->timer(0 => sub { die "fatal\n" });
      my $ticks = 0;
      eval {
        $loop->one_tick
          while $transport->events_sent->@* == $sent && $ticks++ < 100;
        1;
      } or return $@;
      return undef;
    };

    before each => sub { $loop = Mojo::IOLoop->new };

    it 'captures errors after the loop was reset' => sub {
      $loop->timer(0 => sub {});
      $loop->reset;
      $loop->reactor->catch(sub {});

      is_deeply [$run_failing_timer->(), scalar $transport->events_sent->@*],
        [undef, 1];
    };

    # Ours runs first: one subscribed once is still there
    it 'leaves errors to a subscriber for once, fatal afterwards' => sub {
      $loop->reactor->unsubscribe('error');
      my $handled = 0;
      $loop->reactor->once(error => sub (@) { $handled++ });

      is_deeply
        [
          $run_failing_timer->(),
          $run_failing_timer->(),
          $handled,
          scalar $transport->events_sent->@*,
        ],
        [undef, ref($loop->reactor) . ": Timer failed: fatal\n", 1, 2];
    };

    it 'keeps errors fatal nobody else handles' => sub {
      $loop->reactor->unsubscribe('error');

      is_deeply [$run_failing_timer->(), scalar $transport->events_sent->@*],
        [ref($loop->reactor) . ": Timer failed: fatal\n", 1];
    };
  };

  describe 'with the die handler, which records every throw,' => sub {
    my $previous;
    my $unhandled = { type => 'auto.function.mojo_reactor', handled => false };

    before each => sub {
      $previous = $SIG{__DIE__};
      Sentry::Internal::Process->reset_for_tests;
      $_->setup_once for $integration, Sentry::Integration::DieHandler->new;
    };

    after each => sub { $SIG{__DIE__} = $previous };

    # Each failure of the timer is a new throw of the string reported before
    it 'reports a recurring string every time' => sub {
      my $fails = sub { die "recurring\n" };
      Mojo::IOLoop->timer(0 => $fails) for 1 .. 2;
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* >= 2 }) });

      is_deeply exceptions_sent($transport),
        errors(
          ({ type => 'Error', value => 'recurring', mechanism => $unhandled }) x
            2,
        );
    };

    # Captured before it was ever thrown, it counts as reported for its
    # next throw, in the same scopes only
    it 'reports a string captured elsewhere when thrown' => sub {
      Sentry::Scope->with_isolation_scope(sub ($) {
        Sentry::Scope->get_current_scope->capture_exception("declined\n");
      });
      Mojo::IOLoop->timer(0 => sub { die "declined\n" });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* >= 2 }) });

      is_deeply exceptions_sent($transport),
        errors(
          {
            type => 'Error',
            value => 'declined',
            mechanism => { type => 'generic', handled => true },
          },
          { type => 'Error', value => 'declined', mechanism => $unhandled },
        );
    };

    # Thrown anew by a watcher of the reactor, which runs no callback of
    # the loop that would forget the note
    it 'reports a failure noted before not with its scopes' => sub {
      my $subscribed;
      Mojo::IOLoop->next_tick(sub { $subscribed = 1 });
      run_loop_until(sub { $subscribed });
      Sentry::Scope->with_scope(sub ($scope) {
        $scope->set_tag(unit => 'old');
        eval { die "timeout\n" };
        Sentry::Integration::MojoIOLoop->note_failure($@);
      });
      Mojo::IOLoop->singleton->reactor->timer(0 => sub { die "timeout\n" });
      quietly(sub { run_loop_until(sub { $transport->events_sent->@* }) });

      is_deeply exceptions_sent($transport),
        errors({
          type => 'Error',
          value => 'timeout',
          mechanism => $unhandled,
        });
    };

    it 'reports none the application captured and rethrew' => sub {
      my $called;
      Mojo::IOLoop->timer(0 => sub {
        eval { die "once\n" };
        Sentry::Scope->get_current_scope->capture_exception($@);
        die $@;
      });
      Mojo::IOLoop->timer(0.01 => sub { $called = 1 });
      quietly(sub { run_loop_until(sub { $called }) });

      is_deeply exceptions_sent($transport),
        errors({
          type => 'Error',
          value => 'once',
          mechanism => { type => 'generic', handled => true },
        });
    };
  };

  describe 'leaves exceptions of callbacks alone' => sub {
    my $warnings_of_failing_timer = sub {
      Mojo::IOLoop->timer(0 => sub { die "ignored\n" });
      my $called;
      Mojo::IOLoop->timer(0.01 => sub { $called = 1 });
      return quietly(sub { run_loop_until(sub { $called }) });
    };

    it 'with capture_errors disabled' => sub {
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(transport => $transport, options => {
          integrations => [
            Sentry::Integration::MojoIOLoop->new(capture_errors => 0),
          ],
        }),
      );

      is_deeply
        [scalar $warnings_of_failing_timer->()->@*, $transport->events_sent],
        [1, []];
    };

    it 'when the client does not use it' => sub {
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(transport => $transport, options => {
          default_integrations => 0,
        }),
      );

      is_deeply
        [scalar $warnings_of_failing_timer->()->@*, $transport->events_sent],
        [1, []];
    };

    it 'once it was disabled after subscribing to errors' => sub {
      Mojo::IOLoop->next_tick(sub {}); # subscribes to errors
      stderr_of { Sentry::Integration::MojoIOLoop->disable('test') };
      my $warnings = $warnings_of_failing_timer->();
      Sentry::Internal::Process->reset_for_tests;
      $integration->setup_once;

      is_deeply [scalar $warnings->@*, $transport->events_sent], [1, []];
    };
  };

  describe 'subprocesses' => sub {
    # The span of the subprocess, sent when it ended
    my $span_of = sub ($root) {
      Sentry::Internal::Client::Cores->current->send_buffered('span');
      my ($span) = grep {
        ($_->{parent_span_id} // '') eq $root->span_id
      } $transport->spans->@*;
      my $attributes = $span->{attributes};
      return {
        op => $attributes->{'sentry.op'}{value},
        name => $span->{name},
        status => $span->{status},
        has_pid => defined $attributes->{'process.pid'},
        origin => $attributes->{'sentry.origin'}{value},
      };
    };

    my $run_traced = sub ($child) {
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(transport => $transport, options => {
          integrations => [$integration],
          traces_sample_rate => 1,
        }),
      );
      my $root = Sentry::Scope->get_current_scope->start_span({
        name => 'job',
        parent_span => undef,
      });
      my @parent;
      Sentry::Scope->with_isolation_scope(sub ($scope) {
        $scope->set_tag(unit => 'registered');
        Mojo::IOLoop::Subprocess->new->run($child, sub ($subprocess, @results) {
          @parent = (@results, unit);
        });
      });
      run_loop_until(sub { @parent });
      return ($root, \@parent);
    };

    it 'are recorded as span of the active span' => sub {
      my ($root, $parent) = $run_traced->(sub ($) { return 'result' });

      is_deeply [$span_of->($root), $parent],
        [
          {
            op => 'subprocess',
            name => 'Mojo::IOLoop::Subprocess',
            status => 'ok',
            has_pid => 1,
            origin => 'auto.function.mojo_ioloop',
          },
          ['', 'result', 'registered'],
        ];
    };

    it 'with the status of failed ones' => sub {
      my ($root, $parent) = $run_traced->(sub ($) { die "child\n" });

      is_deeply [$span_of->($root)->{status}, $parent],
        ['error', ["child\n", 'registered']];
    };

    it 'run in clones of their scopes and send their events before exiting' => sub {
      my $flushed = Mojo::File::tempfile;
      $transport->on_flush(sub ($events) {
        # spurt is deprecated in recent Mojolicious, spew missing in old ones
        open my $fh, '>', $flushed or die "$flushed: $!";
        print {$fh} join "\n", $$, map { $_->{message} } $events->@*;
        close $fh or die "$flushed: $!";
      });

      my (undef, $parent) =
        $run_traced->(sub ($) {
          Sentry::Scope->get_isolation_scope->set_tag(child => 1);
          Sentry::Scope->get_current_scope->capture_message('from the child');
          return Sentry::Scope->get_isolation_scope->tags;
        });
      my ($pid, @messages) = split /\n/, $flushed->slurp;

      is_deeply
        [
          $parent,
          Sentry::Scope->get_isolation_scope->tags,
          $pid != $$ ? 'child' : 'parent',
          \@messages,
        ],
        [
          ['', { unit => 'registered', child => 1 }, 'registered'],
          {},
          'child',
          ['from the child'],
        ];
    };
  };

  describe 'subprocess children' => sub {
    it 'drop events captured before their callback starts' => sub {
      my $server = Local::HttpServer->start(undef);
      my $ua = Mojo::UserAgent->new;
      my $connected;
      $ua->on(start => sub ($ua, $tx) {
        $tx->on(connection => sub { $connected = 1 });
      });
      $ua->get($server->url => sub ($ua, $tx) {
        Sentry::Scope->get_current_scope->capture_message(
          'request: ' . ($tx->error // {})->{message},
        );
      });
      run_loop_until(sub { $connected });

      my @child;
      Mojo::IOLoop::Subprocess->new->run(
        sub ($) {
          return [map { $_->{message} } $transport->events_sent->@*],
            $transport->discarded_events;
        },
        sub ($subprocess, $error, @results) { @child = ($error, @results) },
      );
      run_loop_until(sub { @child });
      $server->stop;

      # Mojolicious 9 freezes the parent's connections in the child
      my ($error, $sent, $discarded) = @child;
      is_deeply [$error, $sent, $discarded],
        [
          '',
          [],
          $discarded->@*
            ? [
              {
                reason => 'event_processor',
                category => 'error',
                quantity => 1,
              },
            ]
            : [],
        ];
    };

    # Work done for the parent, unlike a prefork worker
    it 'stay in the trace of the parent outside of requests' => sub {
      my $trace = sub {
        Sentry::Scope->get_isolation_scope
          ->propagation_context
          ->trace_id
          ->to_string;
      };

      my @child;
      Mojo::IOLoop::Subprocess->new->run(
        sub ($) { return $trace->() },
        sub ($subprocess, $error, @results) { @child = ($error, @results) },
      );
      run_loop_until(sub { @child });

      is_deeply \@child, ['', $trace->()];
    };

    it 'do not send what the parent holds back' => sub {
      my $sender = Mock::Sentry::Delivery->new;
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(
          transport => Sentry::Transport::Http->new(
            dsn => Sentry::DSN->parse('https://key@example.com/1')->value,
            delivery => $sender,
            loop_delivery => $sender->loop,
          ),
          options => { integrations => [$integration] },
        ),
      );
      my $hold = Sentry::Internal::Transport::Queue->hold;
      Sentry::Scope->get_current_scope->capture_message('held by the parent');

      my @child;
      Mojo::IOLoop::Subprocess->new->run(
        sub ($) { return scalar $sender->requests->@* },
        sub ($subprocess, $error, @results) { @child = ($error, @results) },
      );
      run_loop_until(sub { @child });
      my $held = Sentry::Internal::Transport::Queue->size;
      $hold->release;

      is_deeply [@child, $held, scalar $sender->requests->@*], ['', 0, 1, 1];
    };
  };

  it 'resumes async subs in their scopes' => sub {
    return pass 'needs Future::AsyncAwait and Mojolicious 9'
      unless Mojo::Promise->can('AWAIT_ON_READY') &&
        eval {
          require Future::AsyncAwait;
          1;
        };

    my $async = eval <<'PERL' or die $@;
      use Future::AsyncAwait;
      async sub ($promise, $record) { await $promise; $record->() }
PERL
    my $promise = Mojo::Promise->new;
    is_deeply
      seen_by_callbacks(1, sub ($record) {
        $async->($promise, $record);
        Mojo::IOLoop->next_tick(sub {
          Sentry::Scope->use_scopes(
            Sentry::Scope->new,
            Sentry::Scope->new,
            sub { $promise->resolve },
          );
        });
      }),
      ['registered', 'process'];
  };

  describe 'if Mojolicious lacks what it relies on' => sub {
    my @cases = (
      ['Mojo::IOLoop::Subprocess', '_start'],

      # Inherited by the reactor
      ['Mojo::EventEmitter', 'has_subscribers', 'Mojo::Reactor'],
      (Mojo::Promise->can('AWAIT_GET')
        ? ['Mojo::Promise', 'AWAIT_ON_READY']
        : ()),
    );

    for my $case (@cases) {
      my ($class, $method, $user) = $case->@*;
      $user //= $class;

      it "is disabled with a warning without ${user}::$method" => sub {
        my $subclass = "My::MojoIOLoop::Without::$method";
        {
          no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
          @{"${subclass}::ISA"} = ('Sentry::Integration::MojoIOLoop');
        }
        hide($class, $method);

        my $stderr = stderr_of { $subclass->new->setup_once };

        is_deeply [$subclass->is_disabled, $stderr],
          [
            1,
            "[Sentry] WARNING: $subclass disabled: missing methods: ${user}::$method\n",
          ];
      };
    }
  };
};

runtests;
