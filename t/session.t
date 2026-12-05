use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::JSON    qw(decode_json encode_json false true);
use Sentry::Session qw(APPLICATION REQUEST);
use Sentry::Client::Buffer::Sessions;
use Time::HiRes ();

# 2026-12-03T10:15:30Z
use constant STARTED => 1_796_292_930;

sub session (%args) {
  return Sentry::Session->new(
    sid         => '11111111-2222-4333-8444-555555555555',
    started     => STARTED,
    pid         => $$,
    release     => 'app@1.0',
    environment => 'production',
    %args,
  );
}

sub exception (%mechanism) {
  return { exception =>
      { values => [{ type => 'Error', mechanism => \%mechanism }] } };
}

sub counted ($session) {
  return [$session->status, $session->errors];
}

# As JSON gets them
sub json ($data) {
  return decode_json(encode_json($data));
}

describe 'Sentry::Session' => sub {
  it 'starts with an id, the time and the user of the scope' => sub {
    my $session = Sentry::Session->start(
      mode    => REQUEST,
      release => 'app@1.0',
      user    => { email => 'jane@example.com' },
    );

    is_deeply [
      $session->sid
        =~ /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
      ? 'uuid'
      : $session->sid,
      abs($session->started - time) < 5,
      $session->mode,
      $session->did,
      $session->pid,
      counted($session)
      ],
      ['uuid', 1, REQUEST, 'jane@example.com', $$, ['ok', 0]];
  };

  describe 'counts' => sub {
    it 'exceptions as errors' => sub {
      my $session = session();
      $session->record_event(exception(handled => true));
      $session->record_event(exception(type    => 'generic'));

      is_deeply counted($session), ['ok', 2];
    };

    it 'an unhandled exception as crash' => sub {
      my $session = session();
      $session->record_event(exception(handled => false));

      is_deeply counted($session), ['crashed', 1];
    };

    it 'events at level error or fatal, but no messages' => sub {
      my $session = session();
      $session->record_event({ message => 'a', level => $_ })
        for qw(error fatal warning info);
      $session->record_event({ message => 'b', level => 'error' },
        message => 1);
      $session->record_event({
        logentry => { message => 'c' }, level => 'error' });

      is_deeply counted($session), ['ok', 2];
    };

    it 'the user of an error event' => sub {
      my $session = session();
      $session->record_event({ %{ exception() }, user => { id => 7 } });
      $session->record_event({ message => 'a', user => { id => 8 } });

      is $session->did, '7';
    };

    # The hash slice of an alias like grep's would add the keys missing in it
    it 'leaves the user as it is' => sub {
      my $user = { id => 7 };
      session()->set_user($user);

      is_deeply $user, { id => 7 };
    };

    it 'nothing once ended' => sub {
      my $session = session()->end;
      $session->record_event(exception(handled => false));
      $session->set_user({ id => 1 });

      is_deeply [counted($session), $session->did], [['exited', 0], undef];
    };
  };

  describe 'ends' => sub {
    it 'as exited' => sub {
      my $session = session();
      $session->record_event(exception());
      $session->end;

      is_deeply [counted($session), $session->outcome],
        [['exited', 1], 'errored'];
    };

    it 'as crashed, counting the crash as error' => sub {
      is_deeply [counted(session()->end('crashed')), session()->end->outcome],
        [['crashed', 1], 'exited'];
    };

    it 'as crashed, counting a captured crash once' => sub {
      my $session = session();
      $session->record_event(exception(handled => false));
      $session->end('crashed');

      is_deeply [counted($session), $session->outcome],
        [['crashed', 1], 'crashed'];
    };

    it 'as crashed after a crash, whatever the status given' => sub {
      my $session = session();
      $session->record_event(exception(handled => false));
      $session->end('exited');

      is_deeply counted($session), ['crashed', 1];
    };

    it 'once' => sub {
      my $session = session()->end;
      my $ended   = $session->ended;
      $session->end('crashed');

      is_deeply [counted($session), $session->ended], [['exited', 0], $ended];
    };
  };

  it 'tells whether it is the one of this process' => sub {
    is_deeply [
      session()->belongs_to_this_process,
      session(pid => $$ + 1)->belongs_to_this_process
      ],
      [1, ''];
  };

  it 'is a session item' => sub {
    my $session = session(did => '42', errors => 2)->end;
    $session->ended(STARTED + 2.5);

    is_deeply json($session->to_payload),
      {
        sid       => '11111111-2222-4333-8444-555555555555',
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
    my $payload = json(session(environment => undef)->to_payload);
    delete $payload->{timestamp};

    is_deeply $payload,
      {
        sid     => '11111111-2222-4333-8444-555555555555',
        init    => true,
        started => '2026-12-03T10:15:30.000Z',
        status  => 'ok',
        attrs   => { release => 'app@1.0' },
      };
  };
};

describe 'Sentry::Client::Buffer::Sessions' => sub {
  my $buffer;

  before each => sub {
    $buffer = Sentry::Client::Buffer::Sessions->new;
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
    $buffer->add($request->(status  => 'crashed'));
    $buffer->add($request->(started => STARTED + 30));
    $buffer->add($request->(release => 'app@2.0', status => 'abnormal'));

    is_deeply [$payloads->(), $payloads->()],
      [
        [
          [
            sessions => {
              attrs => { release => 'app@1.0', environment => 'production' },
              aggregates => [
                {
                  started => '2026-12-03T10:15:00.000Z',
                  exited  => 2,
                  errored => 1,
                  crashed => 1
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

  it 'keeps application sessions as they are' => sub {
    my $session = session(mode => APPLICATION)->end;
    $buffer->add($session);

    is_deeply $payloads->(), [[session => json($session->to_payload)]];
  };

  it 'is due a minute after the first session' => sub {
    my $before = $buffer->is_due;
    $buffer->add($request->());

    # The buffer's clock: time() may lag it by a tick, e.g. on Linux
    my $now = Time::HiRes::time();

    is_deeply [
      $before,
      $buffer->is_due($now + 59),
      $buffer->is_due($now + 61)
      ],
      ['', '', 1];
  };

  it 'forgets the sessions of the parent process' => sub {
    $buffer->add($request->());
    $buffer->_pid($$ + 1);

    is_deeply [$payloads->(), $buffer->is_due(time + 120)], [[], ''];
  };
};

runtests;
