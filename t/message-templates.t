use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::SDK;
use Sentry::Transport::Memory;

my $transport;

{

  package My::Cart;
  use overload '""' => sub {'cart 7'}, fallback => 1;
  sub new ($class) { bless {}, $class }
}

# What makes the message of an event and its grouping
sub message_of ($event) {
  return { map { ($_ => $event->{$_}) }
    grep { exists $event->{$_} } qw(level message logentry tags) };
}

sub init (%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({
    dsn       => 'https://key@sentry.example.com/1',
    transport => $transport,
    %options
  });
  return;
}

sub sent_message (@arguments) {
  $transport->clear;
  Sentry::SDK->capture_message(@arguments);
  return message_of($transport->events->[-1]);
}

describe 'capture_message' => sub {
  before each => sub {
    init();
  };

  describe 'with parameters' => sub {
    it 'sends the template, the parameters and the formatted text' => sub {
      is_deeply sent_message('Cart %s has %d items', ['6f1c', 3]),
        {
          level    => 'info',
          logentry => {
            message   => 'Cart %s has %d items',
            params    => ['6f1c', 3],
            formatted => 'Cart 6f1c has 3 items',
          },
        };
    };

    it 'takes a level' => sub {
      is_deeply sent_message('Cart %s failed', ['6f1c'], 'warning'),
        {
          level    => 'warning',
          logentry => {
            message   => 'Cart %s failed',
            params    => ['6f1c'],
            formatted => 'Cart 6f1c failed',
          },
        };
    };

    it 'takes a capture context' => sub {
      is_deeply sent_message('Cart %s failed',
        ['6f1c'], { level => 'error', tags => { shop => 'books' } }),
        {
          level    => 'error',
          tags     => { shop => 'books' },
          logentry => {
            message   => 'Cart %s failed',
            params    => ['6f1c'],
            formatted => 'Cart 6f1c failed',
          },
        };
    };

    it 'keeps the template of messages differing in their parameters' => sub {
      my @templates
        = map { sent_message('Cart %s failed', [$_])->{logentry}{message} }
        qw(6f1c 9a2b);
      is_deeply \@templates, ['Cart %s failed', 'Cart %s failed'];
    };

    it 'formats a template not matching its parameters without warning' =>
      sub {
        my @messages;
        my $stderr = stderr_of {
          @messages
          = map { sent_message($_->@*)->{logentry}{formatted} }
          ['%d items', ['many']], ['%s and %s', ['one']],
          ['%99999999999999999999d items', [3]];
        };
        is_deeply [$stderr, \@messages],
        ['', ['0 items', 'one and ', '%99999999999999999999d items']];
      };

 # https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/:
 # Relay limits the message, SDKs should not
    it 'sends parameters limited like other data, the text whole' => sub {
      init(max_value_length => 10);

      is_deeply sent_message('%s: %s', [My::Cart->new, 'abcdefghijkl'])
        ->{logentry},
        {
          message   => '%s: %s',
          params    => ['cart 7', 'abcdefg...'],
          formatted => 'cart 7: abcdefghijkl',
        };
    };

    it 'uses a copy of the parameters' => sub {
      my @parameters = ('6f1c');
      Sentry::SDK->configure_scope(sub ($scope) {
        $scope->add_event_processor(
          sub ($event, $) {
            @parameters = ('changed');
            return $event;
          }
        );
      });

      is_deeply sent_message('Cart %s', \@parameters)->{logentry}{params},
        ['6f1c'];
    };

    it 'lets before_send see and change the log entry' => sub {
      my $seen;
      init(
        before_send => sub ($event, $) {
          $seen = { $event->{logentry}->%* };
          $event->{logentry}{params} = ['[redacted]'];
          return $event;
        },
      );

      my $sent = sent_message('Mail to %s bounced', ['jane@example.com']);
      is_deeply [$seen, $sent->{logentry}],
        [
          {
            message   => 'Mail to %s bounced',
            params    => ['jane@example.com'],
            formatted => 'Mail to jane@example.com bounced',
          },
          {
            message   => 'Mail to %s bounced',
            params    => ['[redacted]'],
            formatted => 'Mail to jane@example.com bounced',
          }
        ];
    };
  };

  describe 'without parameters' => sub {
    it 'sends the message as it is' => sub {
      is_deeply [
        sent_message('Payment provider slow'),
        sent_message('Payment provider slow', 'warning'),
        sent_message(
          'Payment provider slow', { tags => { shop => 'books' } }
        ),
        sent_message('100% done', []),
        ],
        [
          { level => 'info',    message => 'Payment provider slow' },
          { level => 'warning', message => 'Payment provider slow' },
          {
            level   => 'info',
            message => 'Payment provider slow',
            tags    => { shop => 'books' },
          },
          { level => 'info', message => '100% done' },
        ];
    };

    it 'takes a level and a capture context' => sub {
      my @messages;
      my $stderr = stderr_of {
        @messages = (
          sent_message(
            'Payment provider slow',
            'warning',
            { tags => { shop => 'books' } }
          ),
          sent_message(
            'Cart %s failed', ['6f1c'],
            'warning', { tags => { shop => 'books' } }
          ),
        );
      };
      is_deeply [$stderr, \@messages],
        [
          '',
          [
            {
              level   => 'warning',
              message => 'Payment provider slow',
              tags    => { shop => 'books' },
            },
            {
              level    => 'warning',
              tags     => { shop => 'books' },
              logentry => {
                message   => 'Cart %s failed',
                params    => ['6f1c'],
                formatted => 'Cart 6f1c failed',
              },
            },
          ]
        ];
    };
  };
};

runtests;
