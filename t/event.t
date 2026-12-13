use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::DSN;
use Sentry::Internal::Event;
use Sentry::Internal::JSON qw(encode_json false true);
use Sentry::Internal::Stacktrace;

{

  # Frames as the stack trace of an exception would send them
  package My::Stacktrace;
  use parent -norequire, 'Sentry::Internal::Stacktrace';
  sub new        ($class) { bless {}, $class }
  sub to_payload ($self)  { { frames => [{ function => 'main' }] } }
}

my $dsn
  = Sentry::DSN->parse('https://public:secret@sentry.example.com/42')->value;
my %sdk = (name => 'sentry.perl', version => '2.0.0');

sub synthetic ($value) {
  return {
    value     => $value,
    mechanism => { type => 'generic', handled => true, synthetic => true },
  };
}

describe 'Sentry::Internal::Event' => sub {
  describe 'from_hash()' => sub {
    it 'makes feedback of type feedback, else an error or message' => sub {
      is_deeply [
        map { ref Sentry::Internal::Event->from_hash($_) }
          { type => 'feedback' },
        { message => 'hi' },
        { type    => 'transaction' }
        ],
        [
        qw(Sentry::Internal::Event::Feedback Sentry::Internal::Event::Error Sentry::Internal::Event::Error)
        ];
    };

    it 'has an accessor for each field it knows' => sub {
      my %data = (
        logger      => 'cron',
        level       => 'warning',
        tags        => { a => 1 },
        fingerprint => ['x'],
      );
      my $event = Sentry::Internal::Event->from_hash(\%data);

      is_deeply {
        map { ($_ => $event->$_) } keys %data
      }, \%data;
    };

    it 'dies for data that is no hash' => sub {
      is_deeply [
        map {
          eval { Sentry::Internal::Event->from_hash($_) };
          $@
        } 'x',
        []
        ],
        ["it is no hash\n", "it is no hash\n"];
    };

    it 'normalizes the shapes the protocol allows, keeping the rest' => sub {
      my $event = Sentry::Internal::Event->from_hash({
        fingerprint => 'mine',
        breadcrumbs => { values => [{ message => 'a' }] },
        exception   => [{ type => 'Error' }],
        threads     => { values => [{ id => '1' }] },
        culprit     => 'kept as given',
        user        => undef,
      });

      is_deeply $event->to_hash,
        {
          fingerprint => ['mine'],
          breadcrumbs => [{ message => 'a' }],
          exception   => { values => [{ type => 'Error' }] },
          threads     => { values => [{ id   => '1' }] },
          culprit     => 'kept as given',
        };
    };

    it 'leaves out fields of the wrong shape, with a warning' => sub {
      my $event;
      my $stderr = stderr_of {
        $event = Sentry::Internal::Event->from_hash({
          message   => 'kept',
          tags      => 'no hash',
          exception => { values => [{ type => 'Error' }, 'junk'] },
          threads   => 'none',
        });
      };

      is_deeply [$event->to_hash, [sort split /\n/, $stderr]],
        [
          {
            message   => 'kept',
            exception => { values => [{ type => 'Error' }] }
          },
          [
            '[Sentry] WARNING: Leaving out the event field tags, which is no hash',
            '[Sentry] WARNING: Leaving out the event field threads, which is no list',
            '[Sentry] WARNING: Leaving out the values of exception that are no hashes',
          ]
        ];
    };

    it 'leaves the given data alone' => sub {
      my %data
        = (contexts => { os => { name => 'linux' } }, tags => { a => 1 });
      Sentry::Internal::Event->from_hash(\%data)
        ->fill_contexts(runtime => {})
        ->to_payload;

      is_deeply \%data,
        { contexts => { os => { name => 'linux' } }, tags => { a => 1 } };
    };
  };

  describe 'update()' => sub {
    it 'is the only way to set fields, checked as from_hash checks them' =>
      sub {
        my $event = Sentry::Internal::Event->from_hash({ message => 'm' });
        my $read_only
        = !eval { $event->message('changed'); 1 } && $@ =~ /read-only/;
        my $stderr = stderr_of {
          $event->update(
            fingerprint => 'one',
            user        => 'no hash',
            level       => 'info'
          );
        };

        is_deeply [$read_only, $event->to_hash, $stderr],
        [
          !!1,
          { message => 'm', fingerprint => ['one'], level => 'info' },
          "[Sentry] WARNING: Leaving out the event field user, which is no hash\n"
        ];
      };

    it 'dies on names that are no field' => sub {
      my $event = Sentry::Internal::Event->from_hash({});

      is eval { $event->update(mesage => 'typo'); 1 } ? undef : $@,
        "Sentry::Internal::Event::Error has no field mesage\n";
    };
  };

  describe 'to_hash()' => sub {
    it 'has the stack traces as sent, in copies of the values' => sub {
      my $value = { type => 'Error', stacktrace => My::Stacktrace->new };
      my $event
        = Sentry::Internal::Event->from_hash({ exception => [$value] });
      $event->to_hash->{exception}{values}[0]{type} = 'changed';

      is_deeply [$event->to_hash, ref $value->{stacktrace}],
        [
          {
            exception => {
              values => [{
                type       => 'Error',
                stacktrace => { frames => [{ function => 'main' }] }
              }]
            }
          },
          'My::Stacktrace'
        ];
    };
  };

  describe 'through()' => sub {
    it 'passes the data and makes an event of its class of the result' =>
      sub {
        my $event = Sentry::Internal::Event->from_hash({ type => 'feedback' });
        my $seen;
        my $result = $event->through(sub ($data) {
          $seen = { $data->%* };
          return { level => 'info' };
        });

        is_deeply [$seen, ref $result, $result->to_hash],
        [
          { type => 'feedback' },
          'Sentry::Internal::Event::Feedback',
          { type => 'feedback', level => 'info' }
        ];
      };

    it 'returns undef if the code does' => sub {
      is(Sentry::Internal::Event->from_hash({})->through(sub ($) {undef}),
        undef);
    };
  };

  describe 'to_payload()' => sub {
    it
      'sends breadcrumbs wrapped, tags as strings, no fields without value' =>
      sub {
        my $flag    = 1;
        my $payload = Sentry::Internal::Event->from_hash({
          message     => 'hi',
          breadcrumbs => [{ message => 'a' }],
          tags        => { count => 3, flag => \$flag, long => 'x' x 201 },
          extra       => {},
          level       => undef,
        })->to_payload;

        is encode_json($payload),
        encode_json({
          message     => 'hi',
          breadcrumbs => { values => [{ message => 'a' }] },
          tags => { count => '3', flag => 'true', long => 'x' x 197 . '...' },
        });
      };

    it 'sends no empty breadcrumbs' => sub {
      my $event = Sentry::Internal::Event->from_hash({
        message => 'hi', breadcrumbs => [] });

      is_deeply $event->to_payload, { message => 'hi' };
    };
  };

  describe 'to_envelope()' => sub {
    it 'wraps an error event' => sub {
      my $event = {
        event_id => 'abc',
        message  => 'hi',
        sdk      => { %sdk, integrations => ['Foo'] },
      };
      my $envelope
        = Sentry::Internal::Event->from_hash($event)->to_envelope($dsn);

      is_deeply [
        $envelope->headers,
        [map { [$_->type, $_->category, $_->payload] } $envelope->items->@*]
        ],
        [
          {
            event_id => 'abc',
            dsn      => 'https://public@sentry.example.com/42',
            sdk      => \%sdk,
          },
          [['event', 'error', $event]]
        ];
    };

    # It is frozen: the head of the trace may run another release
    it 'carries the dynamic sampling context of its trace as it is' => sub {
      my %context = (
        trace_id    => 'trace',
        public_key  => 'public',
        release     => 'head-1.0',
        environment => 'staging',
        transaction => 'GET /users',
        sampled     => 'true',
        sample_rate => '0.5',
        sample_rand => '0.123456',
      );
      my $envelope = Sentry::Internal::Event->from_hash({
        event_id    => 'abc',
        transaction => '/users',
        release     => '1.0',
        environment => 'production',
        contexts    => { trace => { trace_id => 'trace', span_id => 's' } },
      })->to_envelope($dsn, {%context});

      is_deeply [$envelope->headers, $envelope->items->[0]->payload],
        [
          {
            event_id => 'abc',
            dsn      => 'https://public@sentry.example.com/42',
            trace    => \%context,
          },
          {
            event_id    => 'abc',
            transaction => '/users',
            release     => '1.0',
            environment => 'production',
            contexts    => { trace => { trace_id => 'trace', span_id => 's' } },
          }
        ];
    };

    it 'adds what is known of its trace without dynamic sampling context' =>
      sub {
        my $envelope = Sentry::Internal::Event->from_hash({
          event_id => 'abc',
          release  => '1.0',
          contexts => { trace => { trace_id => 'mine' } }
        })->to_envelope($dsn);

        is_deeply $envelope->headers->{trace},
        { trace_id => 'mine', public_key => 'public', release => '1.0' };
      };

    it 'has no trace header without trace context' => sub {
      ok !
        exists Sentry::Internal::Event->from_hash({ event_id => 'abc' })
        ->to_envelope($dsn, { trace_id => 'trace' })
        ->headers->{trace};
    };
  };
};

describe 'Sentry::Internal::Event::Error' => sub {
  it 'tells the thrown exceptions apart from the synthetic one' => sub {
    my $cause    = { type => 'Cause' };
    my $captured = {
      type      => 'Error',
      mechanism => { type => 'generic', handled => false }
    };
    my @events
      = map { Sentry::Internal::Event->from_hash($_) }
      { exception => [$cause, $captured] },
      { message   => 'hi', exception => [synthetic('hi')] };

    is_deeply [
      map {
        [[$_->thrown_exceptions], $_->captured_exception, $_->is_unhandled]
      } @events
      ],
      [[[$cause, $captured], $captured, !!1], [[], undef, !!0]];
  };

  # https://develop.sentry.dev/sdk/telemetry/errors/#capturemessage
  describe 'with_synthetic_exception()' => sub {
    it 'adds the stack trace to a message as synthetic exception' => sub {
      my $stacktrace = My::Stacktrace->new;
      my @events
        = map { Sentry::Internal::Event->from_hash($_) } { message => 'plain' },
        { logentry => { message   => 'Cart %s', formatted => 'Cart 7' } },
        { message  => { formatted => 'legacy' } };

      is_deeply [
        map {
              $_->lacks_stacktrace
            ? $_->with_synthetic_exception($stacktrace)->to_hash->{exception}
            : undef
        } @events
        ],
        [
          map { {
            values => [{
              synthetic($_)->%*,
              stacktrace => { frames => [{ function => 'main' }] }
            }]
          } } 'plain',
          'Cart 7', 'legacy'
        ];
    };

    it 'is not for events carrying a stack trace or no message' => sub {
      is_deeply [
        map { Sentry::Internal::Event->from_hash($_)->lacks_stacktrace }
          { message => 'hi', exception => [{ type => 'Error' }] },
        { message => 'hi', threads    => [{ id => '1' }] },
        { message => 'hi', stacktrace => { frames => [] } },
        { extra   => { a => 1 } },
        ],
        [!!0, !!0, !!0, !!0];
    };
  };
};

describe 'Sentry::Internal::Event::Feedback' => sub {
  # https://develop.sentry.dev/sdk/telemetry/feedbacks/#capture-feedback
  it 'takes the fields of the spec, in the feedback context' => sub {
    my $feedback;
    my $stderr = stderr_of {
      $feedback = Sentry::Internal::Event::Feedback->from_feedback({
        message             => 'Broken',
        contact_email       => 'jane@example.com',
        name                => 'Jane',
        url                 => 'https://example.com/',
        associated_event_id => '9ec79c33ec9942ab8353589fcb2e04dc',
        replay_id           => 7,
        email               => 'old name',
      });
    };

    is_deeply [$feedback->to_payload, $stderr],
      [
        {
          type     => 'feedback',
          level    => 'info',
          contexts => {
            feedback => {
              message             => 'Broken',
              contact_email       => 'jane@example.com',
              name                => 'Jane',
              url                 => 'https://example.com/',
              associated_event_id => '9ec79c33ec9942ab8353589fcb2e04dc',
              replay_id           => '7',
            }
          },
        },
        "[Sentry] WARNING: Ignoring unknown feedback fields email\n"
      ];
  };

  it 'stays feedback whatever type its data claims' => sub {
    my $feedback
      = Sentry::Internal::Event::Feedback->from_hash({ type => 'event' });

    is_deeply [$feedback->item_type->value, $feedback->to_hash],
      ['feedback', { type => 'feedback' }];
  };
};

runtests;
