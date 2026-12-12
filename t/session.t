use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Fork            qw(in_child);
use Local::Mock            qw(stub);
use Sentry::Internal::JSON qw(decode_json encode_json false true);
use Sentry::Internal::Event;
use Sentry::Internal::ReleaseHealth::Session
  qw(ABNORMAL APPLICATION CRASHED EXITED REQUEST UNHANDLED);
use Sentry::Internal::Client::Buffer::Sessions;
use Sentry::Internal::Process;
use Sentry::Internal::Runtime;
use Sentry::Test::Clock;
use Sentry::Test::Ids;

# 2026-12-03T10:15:30Z
use constant STARTED => 1_796_292_930;

sub session (%args) {
  return Sentry::Internal::ReleaseHealth::Session->new(
    sid         => '11111111-2222-4333-8444-555555555555',
    started     => STARTED,
    owner       => Sentry::Internal::Process->id,
    release     => 'app@1.0',
    environment => 'production',
    %args,
  );
}

sub exception (%mechanism) {
  return { exception =>
      { values => [{ type => 'Error', mechanism => \%mechanism }] } };
}

# As once an exception no eval catches ends the process
sub dying () {
  stub('Sentry::Internal::Process', 'is_dying', sub ($) { !!1 });
  return;
}

# Events are recorded as the pipeline has them
sub record ($session, $data, %how) {
  return $session->record_event(Sentry::Internal::Event->from_hash($data),
    %how);
}

sub counted ($session) {
  return [$session->status, $session->errors];
}

# As JSON gets them
sub json ($data) {
  return decode_json(encode_json($data));
}

describe 'Sentry::Internal::ReleaseHealth::Session' => sub {
  it 'starts with an id, the time and the user of the scope' => sub {
    my $clock   = Sentry::Test::Clock->freeze(STARTED);
    my $ids     = Sentry::Test::Ids->sequential;
    my $session = Sentry::Internal::ReleaseHealth::Session->start(
      mode    => REQUEST,
      release => 'app@1.0',
      user    => { email => 'jane@example.com' },
    );

    is_deeply [
      $session->sid, $session->started, $session->mode,
      $session->did, $session->owner,   counted($session)
      ],
      [
        Sentry::Test::Ids->session_id(1), STARTED,
        REQUEST,                          'jane@example.com',
        Sentry::Internal::Process->id,    ['ok', 0]
      ];
  };

  describe 'counts' => sub {
    it 'exceptions at level error, fatal or none as errors' => sub {
      my $session = session();
      record($session, { %{ exception(handled => true) }, level => $_ })
        for qw(error fatal);
      record($session, exception(type => 'generic'));

      is_deeply counted($session), ['ok', 3];
    };

    it 'no event below level error' => sub {
      my $session = session();
      record($session, { %{ exception(handled => false) }, level => $_ })
        for qw(warning info debug);

      is_deeply counted($session), ['ok', 0];
    };

    # The request or the program went on: only the end of the process is a
    # crash
    it 'an unhandled exception as unhandled' => sub {
      my $session = session();
      record($session, exception(handled => false));

      is_deeply counted($session), ['unhandled', 1];
    };

    it 'a fatal unhandled exception as unhandled while the process lives' =>
      sub {
        my $session = session();
        record($session,
          { %{ exception(handled => false) }, level => 'fatal' });

        is_deeply counted($session), ['unhandled', 1];
      };

    it 'an unhandled exception as crash while the process dies' => sub {
      dying();
      my $session = session();
      record($session, exception(handled => false));

      is_deeply counted($session), ['crashed', 1];
    };

    # The crash itself is always an error
    it 'the crash as error at any level' => sub {
      dying();
      my $session = session();
      record($session,
        { %{ exception(handled => false) }, level => 'warning' });

      is_deeply counted($session), ['crashed', 1];
    };

    it 'a handled exception as error only while the process dies' => sub {
      dying();
      my $session = session();
      record($session, exception(handled => true));

      is_deeply counted($session), ['ok', 1];
    };

    it 'a crash after an unhandled exception' => sub {
      my $session = session();
      record($session, exception(handled => false));
      dying();
      record($session, exception(handled => false));

      is_deeply counted($session), ['crashed', 2];
    };

    # Without level, Sentry takes an event as error. Only capture_message
    # does not count, a log record captured as event does.
    it 'events at level error, fatal or none, but no messages' => sub {
      my $session = session();
      record($session, { message => 'a', level => $_ })
        for qw(error fatal warning info);
      record($session, { message => 'b' });
      record($session, { message => 'c', level => 'error' }, message => 1);
      record(
        $session,
        { %{ exception() }, message => 'c', level => 'error' },
        message => 1
      );
      record($session, { logentry => { message => 'd' }, level => 'error' });
      record($session,
        { logentry => { message => 'e' }, level => 'warning' });

      is_deeply counted($session), ['ok', 4];
    };

    # The synthetic exception of attach_stacktrace carries a stack trace,
    # nothing thrown: a log record with it counts as error, but handled
    it 'a synthetic exception is not unhandled' => sub {
      my $session   = session();
      my $synthetic = {
        exception => {
          values => [{
            value     => 'low stock',
            mechanism =>
              { type => 'generic', handled => false, synthetic => true }
          }]
        }
      };
      record(
        $session,
        { %$synthetic, message => 'low stock', level => 'error' },
        message => 1
      );
      record(
        $session,
        {
          %$synthetic,
          logentry => { message => 'low stock' },
          level    => 'error'
        }
      );

      is_deeply counted($session), ['ok', 1];
    };

    it 'the user of every event, the last one winning' => sub {
      my $session = session();
      record($session, { %{ exception() }, user => { id => 7 } });
      my $by_error = $session->did;
      record(
        $session,
        { message => 'a', level => 'info', user => { id => 8 } },
        message => 1
      );

      is_deeply [$by_error, $session->did, counted($session)],
        ['7', '8', ['ok', 1]];
    };

    # The hash slice of an alias like grep's would add the keys missing in it
    it 'leaves the user as it is' => sub {
      my $user = { id => 7 };
      session()->set_user($user);

      is_deeply $user, { id => 7 };
    };

    it 'nothing once ended' => sub {
      my $session = session()->end;
      record($session, exception(handled => false));
      $session->set_user({ id => 1 });

      is_deeply [counted($session), $session->did], [['exited', 0], undef];
    };
  };

  describe 'ends' => sub {
    it 'as exited' => sub {
      my $session = session();
      record($session, exception());
      $session->end;

      is_deeply [counted($session), $session->outcome],
        [['exited', 1], 'errored'];
    };

    it 'as crashed, counting the crash as error' => sub {
      is_deeply [counted(session()->end(CRASHED)), session()->end->outcome],
        [['crashed', 1], 'exited'];
    };

    it 'as crashed, counting a captured crash once' => sub {
      dying();
      my $session = session();
      record($session, exception(handled => false));
      $session->end(CRASHED);

      is_deeply [counted($session), $session->outcome],
        [['crashed', 1], 'crashed'];
    };

    it
      'as unhandled after an unhandled exception, whatever the status given' =>
      sub {
        my $session = session();
        record($session, exception(handled => false));
        $session->end(EXITED);

        is_deeply [counted($session), $session->outcome],
        [['unhandled', 1], 'unhandled'];
      };

    # E.g. a process dying of an exception reported before
    it 'as crashed after an unhandled exception if told so' => sub {
      my $session = session();
      record($session, exception(handled => false));
      $session->end(CRASHED);

      is_deeply counted($session), ['crashed', 2];
    };

    it 'as crashed after a crash, whatever the status given' => sub {
      dying();
      my $session = session();
      record($session, exception(handled => false));
      $session->end(EXITED);

      is_deeply counted($session), ['crashed', 1];
    };

    it 'once' => sub {
      my $session = session()->end;
      my $ended   = $session->ended;
      $session->end(CRASHED);

      is_deeply [counted($session), $session->ended], [['exited', 0], $ended];
    };
  };

  it 'tells whether it is the one of this process' => sub {
    is_deeply [
      session()->belongs_to_this_process,
      session(owner => Sentry::Internal::Process->id + 1)
        ->belongs_to_this_process
      ],
      [!!1, !!0];
  };

  it 'is a session item' => sub {
    my $clock   = Sentry::Test::Clock->freeze(STARTED);
    my $session = Sentry::Internal::ReleaseHealth::Session->start(
      release     => 'app@1.0',
      environment => 'production',
      user        => { id => '42' },
    );
    $session->errors(2);
    $clock->advance(2.5);
    $session->end;

    is_deeply json($session->to_payload),
      {
        sid       => $session->sid,
        init      => true,
        started   => '2026-12-03T10:15:30.000Z',
        timestamp => '2026-12-03T10:15:32.500Z',
        status    => 'exited',
        errors    => 2,
        did       => '42',
        duration  => 2.5,
        attrs     => { release => 'app@1.0', environment => 'production' },
      };
  };

  it 'leaves out what it does not know' => sub {
    my $clock = Sentry::Test::Clock->freeze(STARTED + 1);

    is_deeply json(session(environment => undef)->to_payload),
      {
        sid       => '11111111-2222-4333-8444-555555555555',
        init      => true,
        started   => '2026-12-03T10:15:30.000Z',
        timestamp => '2026-12-03T10:15:31.000Z',
        status    => 'ok',
        attrs     => { release => 'app@1.0' },
      };
  };

  # Spec: telemetry/sessions/#session-lifecycle
  it 'gives each changed state once, only the first as init' => sub {
    my $clock     = Sentry::Test::Clock->freeze(STARTED);
    my $session   = session(did => '7');
    my $first     = $session->take_update;
    my $unchanged = $session->take_update;
    record($session, exception(handled => true));
    $session->set_user({ id => '42' });    # sent with did 7 already
    $clock->advance(1.5);

    is_deeply [json($first), $unchanged, json($session->take_update)],
      [
        {
          sid       => '11111111-2222-4333-8444-555555555555',
          init      => true,
          started   => '2026-12-03T10:15:30.000Z',
          timestamp => '2026-12-03T10:15:30.000Z',
          status    => 'ok',
          did       => '7',
          attrs     => { release => 'app@1.0', environment => 'production' },
        },
        undef,
        {
          sid       => '11111111-2222-4333-8444-555555555555',
          seq       => (STARTED + 1.5) * 1000,
          started   => '2026-12-03T10:15:30.000Z',
          timestamp => '2026-12-03T10:15:31.500Z',
          status    => 'ok',
          errors    => 1,
          did       => '7',
          attrs     => { release => 'app@1.0', environment => 'production' },
        },
      ];
  };

  it 'is renewed as a new session of the same user' => sub {
    my $clock   = Sentry::Test::Clock->freeze(STARTED);
    my $ids     = Sentry::Test::Ids->sequential;
    my $session = Sentry::Internal::ReleaseHealth::Session->start(
      release => 'app@1.0',
      user    => { id => '7' }
    );
    record($session, exception(handled => true));
    $session->take_update;
    $clock->advance(86_400);
    my $ended   = $session->renew;
    my @updates = (json($ended->take_update), json($session->take_update));
    $ids->restore;

    is_deeply \@updates,
      [
        {
          sid       => Sentry::Test::Ids->session_id(1),
          seq       => (STARTED + 86_400) * 1000,
          started   => '2026-12-03T10:15:30.000Z',
          timestamp => '2026-12-04T10:15:30.000Z',
          status    => 'exited',
          errors    => 1,
          did       => '7',
          duration  => 86_400,
          attrs     => { release => 'app@1.0' },
        },
        {
          sid       => Sentry::Test::Ids->session_id(2),
          init      => true,
          started   => '2026-12-04T10:15:30.000Z',
          timestamp => '2026-12-04T10:15:30.000Z',
          status    => 'ok',
          did       => '7',
          attrs     => { release => 'app@1.0' },
        },
      ];
  };

  it 'wants to start anew with a user known after its first update' => sub {
    my $clock   = Sentry::Test::Clock->freeze(STARTED);
    my $session = session();
    my $before  = $session->wants_renewal(86_400);
    $session->take_update;
    $session->set_user({ id => '42' });
    my $after = $session->wants_renewal(86_400);
    $session->renew;

    is_deeply [$before, $after, $session->did,
      $session->wants_renewal(86_400)],
      [!!0, !!1, '42', !!0];
  };

  it 'orders its updates within a millisecond and against the clock' => sub {
    my $clock   = Sentry::Test::Clock->freeze(STARTED);
    my $session = session();
    my @seq;
    for my $set_back (0, 0, 10) {
      $clock->set_wall_clock(STARTED - $set_back);
      record($session, { level => 'error' });    # an error to update
      push @seq, $session->take_update->{seq};
    }

    is_deeply \@seq, [undef, STARTED * 1000, STARTED * 1000 + 1];
  };

  # Setting the system's time back must not end a session before it began
  it 'lasts as long as the monotonic clock says' => sub {
    my $clock   = Sentry::Test::Clock->freeze(STARTED);
    my $session = Sentry::Internal::ReleaseHealth::Session->start;
    $clock->advance(3);
    $clock->set_wall_clock(STARTED - 3600);
    $session->end;

    is_deeply [$session->duration, $session->ended], [3, STARTED + 3];
  };
};

describe 'Sentry::Internal::Client::Buffer::Sessions' => sub {
  my $buffer;

  before each => sub {
    $buffer = Sentry::Internal::Client::Buffer::Sessions->new;
  };

  my $request = sub (%args) {
    return session(mode => REQUEST, %args)->end($args{status});
  };

  my $payloads = sub () {
    return [map { [$_->type, json($_->payload)] } $buffer->take_items];
  };

  it 'counts request sessions per release, environment and minute' => sub {
    $buffer->add($request->());
    $buffer->add($request->(started => STARTED + 29));
    $buffer->add($request->(errors  => 1));
    $buffer->add($request->(status  => CRASHED));
    $buffer->add($request->(status  => UNHANDLED, errors => 1));
    $buffer->add($request->(started => STARTED + 30));
    $buffer->add($request->(release => 'app@2.0', status => ABNORMAL));

    is_deeply [$payloads->(), $payloads->()],
      [
        [
          [
            sessions => {
              attrs => { release => 'app@1.0', environment => 'production' },
              aggregates => [
                {
                  started   => '2026-12-03T10:15:00.000Z',
                  exited    => 2,
                  errored   => 1,
                  crashed   => 1,
                  unhandled => 1,
                },
                { started => '2026-12-03T10:16:00.000Z', exited => 1 },
              ],
            }
          ],
          [
            sessions => {
              attrs => { release => 'app@2.0', environment => 'production' },
              aggregates =>
              [{ started => '2026-12-03T10:15:00.000Z', abnormal => 1 }],
            }
          ],
        ],
        []
      ];
  };

  # For the crash-free rate of users
  it 'counts them per user, too' => sub {
    $buffer->add($request->(did => '7'));
    $buffer->add($request->(did => '7', errors => 1));
    $buffer->add($request->(did => '8'));
    $buffer->add($request->());

    is_deeply $payloads->(),
      [[
        sessions => {
          attrs      => { release => 'app@1.0', environment => 'production' },
          aggregates => [
            { started => '2026-12-03T10:15:00.000Z', exited => 1 },
            {
              started => '2026-12-03T10:15:00.000Z',
              did     => '7',
              exited  => 1,
              errored => 1
            },
            { started => '2026-12-03T10:15:00.000Z', did => '8', exited => 1 },
          ],
        }
      ]];
  };

  it 'keeps application sessions, sending their state once' => sub {
    my $session = session(mode => APPLICATION)->end;
    my $state   = json($session->to_payload);
    $buffer->add($session);
    $buffer->add($session);

    is_deeply [$payloads->(), $payloads->()], [[[session => $state]], []];
  };

  it 'holds the start of a program back while it serves requests' => sub {
    Sentry::Internal::Process->reset_for_tests;
    $buffer->add(session(mode => APPLICATION));
    Sentry::Internal::Runtime->runs_web_application;
    my $payloads = $payloads->();
    Sentry::Internal::Process->reset_for_tests;

    is_deeply $payloads, [];
  };

  it 'is due a minute after the first session' => sub {
    my $clock  = Sentry::Test::Clock->freeze;
    my $before = $buffer->is_due;
    $buffer->add($request->());
    $clock->advance(59.9);
    my $not_yet = $buffer->is_due;
    $clock->advance(0.1);

    is_deeply [$before, $not_yet, $buffer->is_due], [!!0, !!0, !!1];
  };

  it 'forgets the sessions of the parent process' => sub {
    my $clock = Sentry::Test::Clock->freeze;
    $buffer->add($request->());
    $clock->advance(120);

    is_deeply [in_child(sub { ($buffer->is_due, $payloads->()) })], [!!0, []];
  };
};

runtests;
