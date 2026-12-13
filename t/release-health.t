use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(capture);
use Local::Fork qw(in_child);
use Local::HttpServer;
use Local::Mock qw(stub);
use Local::Scopes qw(fresh_scopes);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::JSON qw(decode_json encode_json json_false json_true);
use Sentry::Internal::Runtime;
use Sentry::Internal::TransactionSource;
use Sentry::Internal::ReleaseHealth::Session qw(CRASHED);
use Sentry::SDK;
use Sentry::Severity;
use Time::HiRes qw(time);
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Test::Ids;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Queue;
use Sentry::Instrumentation::Web::Request;
use Sentry::Internal::Process ();

use constant EPOCH => 1_767_225_630; # 2026-01-01T00:00:30Z

my ($transport, $clock, $ids);

sub init(%options) {
  Sentry::SDK->init({
    transport => $transport,
    release => 'app@1.0',
    %options,
  });
}

# The session items
sub sessions() {
  return [
    map { [$_->type, decode_json(encode_json($_->payload))] }
      grep { $_->type eq 'session' || $_->type eq 'sessions' }
      map { $_->items->@* }
      $transport->envelopes->@*,
  ];
}

sub capture_unhandled($exception, $level = Sentry::Severity::ERROR) {
  Sentry::Scope->get_current_scope->capture_exception($exception, {
    mechanism => { type => 'test', handled => 0 },
    level => $level,
  });
  return;
}

# An unhandled exception the process dies of, as the die handler sees it
sub capture_crash($exception) {
  stub('Sentry::Internal::Process', 'is_dying', sub ($) { !!1 });
  capture_unhandled($exception);
  return;
}

# The types of the items of each envelope
sub envelopes() {
  return [map { [map { $_->type } $_->items->@*] } $transport->envelopes->@*];
}

# The session of the program; ($n) the nth the test started, which
# lasted as long as the clock was advanced. Keys given undef are left out.
sub application_session($n = 1, %payload) {
  my %session = (
    sid => Sentry::Test::Ids->session_id($n),
    init => json_true,
    started => '2026-01-01T00:00:30.000Z',
    timestamp => '2026-01-01T00:00:30.000Z',
    duration => 0,
    status => 'exited',
    attrs => { release => 'app@1.0', environment => 'production' },
    %payload,
  );
  return [
    session => {
      map { defined $session{$_} ? ($_ => $session{$_}) : () } keys %session,
    },
  ];
}

# The first update of one still running
sub running_session($n = 1, %payload) {
  return application_session($n, status => 'ok', duration => undef, %payload);
}

# A later update, $seconds after EPOCH
sub later_update($n, $seconds, %payload) {
  return application_session(
    $n,
    init => undef,
    seq => (EPOCH + $seconds) * 1000,
    %payload,
  );
}

# The counts of requests, of those started in the minute of EPOCH
sub request_sessions(@aggregates) {
  return [
    sessions => {
      attrs => { release => 'app@1.0', environment => 'production' },
      aggregates => [
        map { { started => '2026-01-01T00:00:00.000Z', $_->%* } } @aggregates,
      ],
    },
  ];
}

sub request($cb = sub ($request) {}) {
  Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
    my $request = Sentry::Instrumentation::Web::Request->begin(
      name => 'GET /',
      source => Sentry::Internal::TransactionSource::URL,
    );
    $cb->($request);
    $request->finish(200);
    $request->release;
  });
  return;
}

describe 'Release health' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    fresh_scopes();
    $transport = Sentry::Transport::Memory->new;
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    $ids = Sentry::Test::Ids->sequential;
  };

  after each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $_->restore for grep { defined } $ids;
    $clock->unfreeze if $clock;
    undef $_ for $ids, $clock;
  };

  describe 'of a program' => sub {
    it 'is one session, sent when the client closes' => sub {
      init();
      Sentry::SDK->capture_exception("handled\n");
      Sentry::SDK->capture_message('a message', Sentry::Severity::ERROR);
      Sentry::SDK->set_user({ id => 42 });
      my $before = sessions;
      $clock->advance(2.5);
      Sentry::SDK->close;

      is_deeply [$before, sessions],
        [
          [],
          [
            application_session(
              1,
              errors => 1,
              did => '42',
              timestamp => '2026-01-01T00:00:32.500Z',
              duration => 2.5,
            ),
          ],
        ];
    };

    # Sentry takes no update of a session started five days before: a
    # long-running program must not keep it back until it exits
    # Spec: telemetry/sessions/#session-updates-and-sending
    it 'sends its state with each event that changes it after a minute' => sub {
      init();
      $clock->advance(60);
      Sentry::SDK->capture_exception("handled\n");
      my $first = envelopes;
      Sentry::SDK->capture_message('a message', Sentry::Severity::ERROR);
      $clock->advance(1);
      Sentry::SDK->capture_exception("again\n");
      $clock->advance(1.5);
      Sentry::SDK->close;

      is_deeply [$first, envelopes, sessions],
        [
          [['event', 'session']],
          [['event', 'session'], ['event'], ['event', 'session'], ['session']],
          [
            running_session(
              1,
              errors => 1,
              timestamp => '2026-01-01T00:01:30.000Z',
            ),
            later_update(
              1,
              61,
              errors => 2,
              status => 'ok',
              timestamp => '2026-01-01T00:01:31.000Z',
              duration => undef,
            ),
            later_update(
              1,
              62.5,
              errors => 2,
              timestamp => '2026-01-01T00:01:32.500Z',
              duration => 62.5,
            ),
          ],
        ];
    };

    # By then a program serving requests has told so
    it 'waits a minute with its start, also with an event' => sub {
      init();
      Sentry::SDK->capture_exception("handled\n");
      $clock->advance(59);
      my $not_yet = Sentry::Internal::Client::Cores->current->send_due;
      $clock->advance(1);

      is_deeply
        [
          $not_yet,
          Sentry::Internal::Client::Cores->current->send_due,
          envelopes,
          sessions,
        ],
        [
          !!0,
          !!1,
          [['event'], ['session']],
          [
            running_session(
              1,
              errors => 1,
              timestamp => '2026-01-01T00:01:30.000Z',
            ),
          ],
        ];
    };

    # Spec: telemetry/sessions/#session-modes
    it 'is not sent for a program found to serve requests in its first minute' => sub {
      init();
      Sentry::SDK->capture_exception("at start\n");
      Sentry::Internal::Runtime->runs_web_application;
      $clock->advance(60);
      Sentry::Internal::Client::Cores->current->send_due;
      Sentry::SDK->close;

      is_deeply envelopes, [['event']];
    };

    # Spec: telemetry/sessions/#attribute-immutability
    it 'starts anew with a user set after its first update' => sub {
      init();
      $clock->advance(60);
      Sentry::Internal::Client::Cores->current->send_due;
      Sentry::SDK->set_user({ id => 42 });
      Sentry::SDK->capture_exception("for the user\n");
      Sentry::SDK->close;
      my %later = (
        started => '2026-01-01T00:01:30.000Z',
        timestamp => '2026-01-01T00:01:30.000Z',
      );

      is_deeply sessions, [
        running_session(1, timestamp => '2026-01-01T00:01:30.000Z'),
        later_update(
          1,
          60,
          timestamp => '2026-01-01T00:01:30.000Z',
          duration => 60,
        ),
        application_session(2, %later, did => '42', errors => 1),
      ];
    };

    # The renewal sends what the buffer holds, the start of the new one
    # included
    it 'is a new one each day, once an event comes' => sub {
      init();
      $clock->advance(86_400);
      Sentry::SDK->capture_exception("a day later\n");
      Sentry::SDK->close;
      my %next_day = (
        started => '2026-01-02T00:00:30.000Z',
        timestamp => '2026-01-02T00:00:30.000Z',
      );

      is_deeply [envelopes, sessions],
        [
          [['session', 'session'], ['event', 'session'], ['session']],
          [
            running_session(2, %next_day),
            application_session(
              1,
              timestamp => '2026-01-02T00:00:30.000Z',
              duration => 86_400,
            ),
            later_update(
              2,
              86_400,
              %next_day,
              errors => 1,
              status => 'ok',
              duration => undef,
            ),
            later_update(
              2,
              86_400,
              %next_day,
              errors => 1,
              seq => (EPOCH + 86_400) * 1000 + 1,
            ),
          ],
        ];
    };

    it 'is a new one each day while an event loop waits' => sub {
      init();
      $clock->advance(86_399);
      Sentry::Internal::Client::Cores->current->send_due;
      $transport->clear;
      $clock->advance(1);
      Sentry::Internal::Client::Cores->current->send_due;
      my $not_yet = sessions;
      $clock->advance(60);
      Sentry::Internal::Client::Cores->current->send_due;

      is_deeply [$not_yet, sessions],
        [
          [],
          [
            later_update(
              1,
              86_460,
              timestamp => '2026-01-02T00:00:30.000Z',
              duration => 86_400,
            ),
            running_session(
              2,
              started => '2026-01-02T00:00:30.000Z',
              timestamp => '2026-01-02T00:01:30.000Z',
            ),
          ],
        ];
    };

    it 'is not renewed by a forked child' => sub {
      init();
      $clock->advance(86_400);
      my @in_child = in_child(sub {
        Sentry::Internal::Client::Cores->current->send_due;
        return "@{[ Sentry::Scope->get_isolation_scope->session->sid ]}";
      });

      is_deeply \@in_child, [Sentry::Test::Ids->session_id(1)];
    };

    # The sender process counts the requests' sessions; a program's start
    # waits all the same, its end goes at once
    it 'waits with its start for a transport that counts sessions' => sub {
      stub('Sentry::Transport::Memory', 'aggregates_sessions', sub ($) { !!1 });
      init();
      my $at_start = envelopes;
      Sentry::SDK->end_session;

      is_deeply [$at_start, sessions], [[], [application_session(1)]];
    };

    it 'is counted as lost if sending it fails' => sub {
      init();
      stub('Sentry::Transport::Memory', 'send_envelope', sub (@) {
        die "unreachable\n";
      });
      my ($stdout, $stderr) = capture { Sentry::SDK->close };

      is_deeply [$stderr, $transport->discarded_events],
        [
          "[Sentry] ERROR: Sending buffered session failed: unreachable\n",
          [
            {
              reason => 'internal_sdk_error',
              category => 'session',
              quantity => 1,
            },
          ],
        ];
    };

    # The program went on
    it 'ends as unhandled after an unhandled exception' => sub {
      init();
      capture_unhandled("unhandled\n");
      Sentry::SDK->capture_exception("handled\n");
      Sentry::SDK->close;

      is_deeply sessions, [
        application_session(1, errors => 2, status => 'unhandled'),
      ];
    };

    # Both must arrive, also if the network fails while the process ends
    it 'crashes with one the process dies of, sent with its event' => sub {
      init();
      capture_crash("crash\n");
      my $at_crash = envelopes;
      Sentry::SDK->capture_exception("after the crash\n");
      Sentry::SDK->close;

      is_deeply [$at_crash, envelopes, sessions],
        [
          [['event', 'session']],
          [['event', 'session'], ['event']],
          [application_session(1, errors => 1, status => 'crashed')],
        ];
    };

    it 'sends a crash dropped by sampling without its event' => sub {
      init(sample_rate => 0);
      capture_crash("crash\n");
      my $at_crash = envelopes;
      Sentry::SDK->close;

      is_deeply [$at_crash, sessions],
        [
          [['session']],
          [application_session(1, errors => 1, status => 'crashed')],
        ];
    };

    # The die handler crashes it all the same, see 'at exit'
    it 'is not crashed by an event before_send drops' => sub {
      init(before_send => sub ($event, $hint) { undef });
      capture_crash("crash\n");
      my $at_crash = envelopes;
      Sentry::SDK->close;

      is_deeply [$at_crash, sessions], [[], [application_session(1)]];
    };

    it 'leaves the crash of a parent session to the parent' => sub {
      init();
      my $session = Sentry::Scope->get_isolation_scope->session;
      $session->owner($session->owner + 1);
      capture_crash("crash\n");
      Sentry::SDK->close;

      is_deeply envelopes, [['event']];
    };

    it 'leaves the crash of a web application out' => sub {
      init();
      Sentry::Internal::Runtime->runs_web_application;
      capture_crash("crash\n");
      Sentry::SDK->close;

      is_deeply envelopes, [['event']];
    };

    it 'leaves a crash after close out' => sub {
      init();
      my $client = Sentry::SDK->get_client;
      my $session = Sentry::Scope->get_isolation_scope->session;
      $client->close;
      $transport->clear;
      Sentry::Internal::Client::Cores->of($client)->end_session(
        $session,
        CRASHED,
      );

      is_deeply envelopes, [];
    };

    it 'does not count errors below level error' => sub {
      init();
      Sentry::SDK->capture_exception("a warning\n", {
        level => Sentry::Severity::WARNING,
      });
      capture_unhandled("unhandled warning\n", Sentry::Severity::WARNING);
      Sentry::SDK->close;

      is_deeply sessions, [application_session(1)];
    };

    it 'counts errors dropped by sampling, but not filtered ones' => sub {
      init(sample_rate => 0, ignore_errors => ['My::Ignored']);
      Sentry::SDK->capture_exception("sampled\n");
      Sentry::SDK->capture_exception(bless {}, 'My::Ignored');
      Sentry::SDK->close;
      my $sampled = sessions;

      $transport->clear;
      init(before_send => sub ($event, $hint) { undef });
      Sentry::SDK->capture_exception("filtered\n");
      Sentry::SDK->close;

      is_deeply [$sampled, sessions],
        [[application_session(1, errors => 1)], [application_session(2)]];
    };

    # Sampling comes after the developer's filters: what they drop never
    # counts, whatever sampling would have decided
    it 'does not count sampled out errors that a filter drops' => sub {
      init(sample_rate => 0, before_send => sub ($event, $hint) { undef });
      Sentry::SDK->capture_exception("filtered\n");
      Sentry::SDK->configure_scope(sub ($scope) {
        $scope->add_event_processor(sub { undef });
      });
      Sentry::SDK->capture_exception("processed\n");
      Sentry::SDK->close;

      is_deeply sessions, [application_session(1)];
    };

    it 'continues when initialized again with the same release' => sub {
      init();
      Sentry::SDK->capture_exception("before\n");
      init(debug => 0);
      Sentry::SDK->capture_exception("after\n");
      Sentry::SDK->close;

      is_deeply sessions, [application_session(1, errors => 2)];
    };

    # The attributes of a session must not change
    it 'starts another one when initialized with another release' => sub {
      init();
      Sentry::SDK->capture_exception("before\n");
      init(release => 'app@1.1');
      Sentry::SDK->capture_exception("after\n");
      Sentry::SDK->close;

      is_deeply sessions, [
        application_session(1, errors => 1),
        application_session(2, errors => 1, attrs => {
          release => 'app@1.1',
          environment => 'production',
        }),
      ];
    };

    it 'ends when initialized again without release' => sub {
      init();
      init(release => undef);
      Sentry::SDK->capture_exception("after\n");
      my $session = Sentry::Scope->get_isolation_scope->session;
      Sentry::SDK->close;

      is_deeply [$session, sessions], [undef, [application_session(1)]];
    };

    # https://develop.sentry.dev/sdk/telemetry/sessions/#error-counting
    it 'counts events at level error, also log records' => sub {
      init();
      Sentry::SDK->capture_event({
        level => 'error',
        logentry => { message => 'logged' },
      });
      Sentry::SDK->capture_event({ level => 'error', message => 'an event' });
      Sentry::SDK->capture_message('a message', Sentry::Severity::ERROR);
      Sentry::SDK->close;

      is_deeply sessions, [application_session(1, errors => 2)];
    };

    it 'can be ended and started again' => sub {
      init();
      Sentry::SDK->end_session;
      Sentry::SDK->start_session;
      Sentry::SDK->capture_exception("in the second\n");
      Sentry::SDK->close;

      is_deeply sessions, [
        application_session(1),
        application_session(2, errors => 1),
      ];
    };

    it 'is not started by a closed client' => sub {
      init();
      my $core = Sentry::Internal::Client::Cores->current;
      $core->close;

      is_deeply
        [
          $core->start_session(Sentry::Scope->new),
          $core->continue_application_session(Sentry::Scope->new, $core),
        ],
        [undef, undef];
    };

    it 'needs a release and auto_session_tracking' => sub {
      init(release => undef);
      Sentry::SDK->close;
      init(auto_session_tracking => 0);
      Sentry::SDK->close;

      is_deeply sessions, [];
    };

    it 'is not sent for a web application' => sub {
      init();
      Sentry::Internal::Runtime->runs_web_application;
      Sentry::SDK->close;

      is_deeply sessions, [];
    };
  };

  describe 'of requests' => sub {
    it 'counts them per minute, sent with the next flush' => sub {
      init();
      request();
      request(sub ($) { Sentry::SDK->capture_exception("handled\n") });
      request(sub ($request) {
        capture_unhandled("unhandled\n");
        $request->fail;
      });
      request(sub ($request) { $request->fail }); # error ignored
      request(sub ($) { Sentry::SDK->capture_message('only a message') });
      my $before = sessions;
      Sentry::SDK->flush;

      is_deeply [$before, sessions],
        [[], [request_sessions({ exited => 3, errored => 1, unhandled => 1 })]];
    };

    # Its sender process counts them on and sends them every minute, also
    # while the worker waits for its next request
    it 'hands them over at once to a transport that counts them' => sub {
      stub('Sentry::Transport::Memory', 'aggregates_sessions', sub ($) { !!1 });
      init();
      request();
      request(sub ($) { Sentry::SDK->capture_exception("handled\n") });

      is_deeply sessions, [
        request_sessions({ exited => 1 }),
        request_sessions({ errored => 1 }),
      ];
    };

    # E.g. a CGI script dying, which ends its process
    it 'counts a request its process died with as crashed' => sub {
      init();
      request(sub ($request) {
        capture_crash("crash\n");
        Sentry::SDK->capture_exception("after the crash\n");
      });
      Sentry::SDK->flush;

      is_deeply sessions, [request_sessions({ crashed => 1 })];
    };

    it 'counts them per user' => sub {
      init();
      request(sub ($) { Sentry::SDK->set_user({ id => 7 }) });
      request(sub ($) {
        Sentry::SDK->set_user({ id => 7 });
        Sentry::SDK->capture_exception("handled\n");
      });
      request();
      Sentry::SDK->flush;

      is_deeply sessions, [
        request_sessions(
          { exited => 1 },
          { did => '7', exited => 1, errored => 1 },
        ),
      ];
    };

    it 'sends them at the end of a request at most every minute' => sub {
      init();
      request();
      $clock->advance(59.9);
      request();
      my $within_a_minute = sessions;
      $clock->advance(0.1);
      request();

      is_deeply [$within_a_minute, sessions],
        [
          [],
          [
            [
              sessions => {
                attrs => { release => 'app@1.0', environment => 'production' },
                aggregates => [
                  { started => '2026-01-01T00:00:00.000Z', exited => 1 },
                  { started => '2026-01-01T00:01:00.000Z', exited => 2 },
                ],
              },
            ],
          ],
        ];
    };

    it 'keeps errors outside of requests out of them' => sub {
      init();
      request(sub ($) {
        Sentry::SDK->with_scope(sub ($) {
          Sentry::SDK->capture_exception("in a block\n");
        });
      });
      Sentry::SDK->capture_exception("between requests\n");
      request();
      Sentry::SDK->close;

      is_deeply sessions, [request_sessions({ exited => 1, errored => 1 })];
    };

    # E.g. by a script of ModPerl::Registry
    it 'keeps the session of a request the SDK is initialized in' => sub {
      init();
      request(sub ($) {
        init();
        Sentry::SDK->capture_exception("after init\n");
      });
      Sentry::SDK->close;

      is_deeply sessions, [request_sessions({ errored => 1 })];
    };

    it 'are not tracked with auto_session_tracking off' => sub {
      init(auto_session_tracking => 0);
      request();
      Sentry::SDK->close;

      is_deeply sessions, [];
    };
  };

  # Each program runs in a process of its own
  describe 'at exit' => sub {
    my $run = sub ($code) {
      my $program = <<~"PERL";
        my \$transport;
        END {
          require Sentry::Internal::JSON;
          print Sentry::Internal::JSON::encode_json([\$_->type, \$_->payload->{status}]), "\\n"
            for grep { \$_->type =~ /\\Asessions?\\z/ }
            map { \$_->items->\@* } \$transport->envelopes->\@*;
        }
        use Sentry::SDK;
        use Sentry::Transport::Memory;
        \$transport = Sentry::Transport::Memory->new;
        Sentry::SDK->init({ transport => \$transport, release => 'app\@1.0' });
        $code
        PERL
      my ($stdout, undef, $exit_code) = capture {
        system $^X, (map { "-I$_" } grep { !ref } @INC), '-e', $program;
        $? >> 8;
      };
      return [$exit_code, [map { decode_json($_) } split /\n/, $stdout]];
    };

    it 'ends the session of a program as exited' => sub {
      is_deeply $run->('exit 3'), [3, [['session', 'exited']]];
    };

    it 'ends it as crashed with an uncaught exception' => sub {
      is_deeply $run->('die "uncaught\n"'), [255, [['session', 'crashed']]];
    };

    # Reported before: no event tells of the crash
    it 'ends it as crashed with an uncaught exception reported before' => sub {
      is_deeply
        $run->(
          'my $e = "reported\n"; Sentry::SDK->capture_exception($e); die $e',
        ),
        [255, [['session', 'crashed']]];
    };

    # The process died: no event needed
    it 'ends it as crashed with an uncaught exception before_send drops' => sub {
      is_deeply $run->(<<~'PERL'), [255, [['session', 'crashed']]];
      Sentry::SDK->init({ transport => $transport, release => 'app@1.0',
        before_send => sub { undef } });
      die "uncaught\n";
      PERL
    };

    # The first client, closed by the init after it, leaves the session to
    # the second one, which goes on with it
    it 'sends a session another client goes on with once' => sub {
      my $continued = $run->(<<~'PERL');
        Sentry::Internal::Client::Cores->current->send_due;
        Sentry::SDK->init({ transport => $transport, release => 'app@1.0' });
        PERL

      is_deeply $continued, [0, [['session', 'exited']]];
    };

    # E.g. CGI::Application under CGI, whose integration captures it
    it 'ends it as crashed with one an integration captures' => sub {
      is_deeply $run->(<<~'PERL'), [255, [['session', 'crashed']]];
        require Sentry::Internal::Guard;
        Sentry::Internal::Guard->capturing(
          sub { die "uncaught\n" },
          sub ($failed, $error) {
            Sentry::SDK->capture_exception($error,
              { mechanism => { type => 'test', handled => 0 } });
          });
        PERL
    };

    it 'sends the crash with the event of the exception' => sub {
      my $program = <<~'PERL';
        my $transport;
        END {
          print join(' ', map { $_->type } $_->items->@*), "\n"
            for $transport->envelopes->@*;
        }
        use Sentry::SDK;
        use Sentry::Transport::Memory;
        $transport = Sentry::Transport::Memory->new;
        Sentry::SDK->init({ transport => $transport, release => 'app@1.0' });
        die "uncaught\n";
        PERL
      my ($stdout) = capture {
        system $^X, (map { "-I$_" } grep { !ref } @INC), '-e', $program;
      };

      is $stdout, "event session\n";
    };

    # E.g. a FastCGI loop left without Finish, whose END block runs after
    # the one of Sentry::SDK
    it 'sends the sessions of requests ending after the flush' => sub {
      my $program = <<~'PERL';
        our ($transport, $request);
        END {
          print scalar(grep { $_->type eq 'sessions' }
            map { $_->items->@* } $transport->envelopes->@*), "\n";
        }
        END { $request->finish(200) }
        use Sentry::SDK;
        use Sentry::Transport::Memory;
        use Sentry::Instrumentation::Web::Request;
        $transport = Sentry::Transport::Memory->new;
        Sentry::SDK->init({ transport => $transport, release => 'app@1.0' });
        $request = Sentry::Instrumentation::Web::Request->begin(name => 'GET /');
        PERL
      my ($stdout) = capture {
        system $^X, (map { "-I$_" } grep { !ref } @INC), '-e', $program;
      };

      is $stdout, "1\n";
    };

    # client.mdx, client lifecycle: shutdown_timeout bounds the exit, also
    # for the session of the program, which the flush at exit sends
    it 'sends the session of the program within shutdown_timeout' => sub {
      my $sentry = Local::HttpServer->start(undef);
      my $program = <<~'PERL';
        use Sentry::SDK;
        Sentry::SDK->init({
          dsn => $ENV{TEST_DSN}, release => 'app@1.0',
          http_timeout => 5, shutdown_timeout => 0.3,
        });
        PERL
      local $ENV{TEST_DSN} = 'http://key@127.0.0.1:' . $sentry->port . '/1';
      my $started = time;
      capture {
        system $^X, (map { "-I$_" } grep { !ref } @INC), '-e', $program;
      };
      my $exiting = time - $started;
      $sentry->stop;

      ok $exiting < 3, "exited after $exiting seconds";
    };

    it 'leaves the session to the process that started it' => sub {
      is_deeply
        $run->('my $pid = fork // die; exit 0 if !$pid; waitpid $pid, 0'),
        [0, [['session', 'exited']]];
    };
  };
};

runtests;
