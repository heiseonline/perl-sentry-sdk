use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Mock::Sentry::Delivery;
use Sentry::Internal::DataCategory ();
use Sentry::Internal::JSON 'encode_json';
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Internal::Event;
use Sentry::Envelope::Item;
use Sentry::Internal::ItemType;
use Sentry::Test::Clock;

# Envelopes are stamped with the time they are sent at
my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
use constant SENT_AT => '2026-01-01T00:00:00.000Z';

my $dsn = Sentry::DSN->parse(
  'https://public:secret@sentry.example.com/42',
)->value;
my %sdk = (name => 'sentry.perl', version => '2.0.0');

describe 'Sentry::Envelope' => sub {
  describe 'serialize()' => sub {
    it 'writes headers, item headers with byte lengths and payloads' => sub {
      my $envelope = Sentry::Envelope->new(headers => {
        event_id => 'abc',
      })->add_item(
        Sentry::Envelope::Item->new(
          type => Sentry::Internal::ItemType::EVENT,
          payload => { message => "\x{263a}\nline" },
        ),
      )->add_item(
        Sentry::Envelope::Item->new(
          type => Sentry::Internal::ItemType::ATTACHMENT,
          headers => { filename => 'a.txt' },
          payload => "raw\nbytes",
        ),
      );

      my $serialized = $envelope->serialize;
      my ($header) = split /\n/, $serialized;
      my $json = encode_json({ message => "\x{263a}\nline" });

      is_deeply
        [
          Sentry::Internal::JSON::decode_json($header)->{sent_at},
          substr($serialized, length $header),
        ],
        [
          SENT_AT,
          "\n" .
            encode_json({ type => 'event', length => length $json }) .
            "\n" .
            $json .
            "\n" .
            encode_json({
              filename => 'a.txt',
              type => 'attachment',
              length => 9,
            }) .
            "\nraw\nbytes",
        ];
    };

    it 'can be parsed' => sub {
      my $event = { event_id => 'abc', message => 'hi' };
      my $envelope = Sentry::Internal::Event->from_hash($event)->to_envelope(
        $dsn,
      );

      my $parsed = Mock::Sentry::Delivery::parse_envelope($envelope->serialize);

      is_deeply $parsed, {
        header => {
          event_id => 'abc',
          dsn => 'https://public@sentry.example.com/42',
          sent_at => SENT_AT,
        },
        items => [
          {
            header => { type => 'event', length => length encode_json($event) },
            payload => $event,
          },
        ],
      };
    };
  };

  describe 'remove_items()' => sub {
    it 'removes and returns the matching items' => sub {
      my @items = map { Sentry::Envelope::Item->new(type => $_) }
        Sentry::Internal::ItemType::EVENT,
        Sentry::Internal::ItemType::TRANSACTION;
      my $envelope = Sentry::Envelope->new(items => [@items]);

      my @removed = $envelope->remove_items(sub ($item) {
        $item->type eq 'transaction';
      });

      is_deeply [\@removed, $envelope->items], [[$items[1]], [$items[0]]];
    };
  };
};

describe 'Sentry::Envelope::Item' => sub {
  it 'maps item types to rate limit categories' => sub {
    is_deeply
      [
        map { Sentry::Envelope::Item->new(type => $_)->category }
          Sentry::Internal::ItemType::EVENT,
          Sentry::Internal::ItemType::SPAN,
          Sentry::Internal::ItemType::ATTACHMENT,
          Sentry::Internal::ItemType::CHECK_IN,
          Sentry::Internal::ItemType::CLIENT_REPORT,
          Sentry::Internal::ItemType::LOG,
          'unknown',
      ],
      [qw(error span attachment monitor internal log_item default)];
  };

  # Custom transports read it
  it 'has the type as a string, also if given as constant' => sub {
    my $item = Sentry::Envelope::Item->new(
      type => Sentry::Internal::ItemType::SESSION,
    );
    is_deeply [ref \$item->type, $item->type], [SCALAR => 'session'];
  };

  it 'counts what batches hold, and their size' => sub {
    my $item = Sentry::Envelope::Item->for_batch(
      Sentry::Internal::ItemType::LOG,
      [{ body => 'a' }],
    );
    is_deeply [$item->type, $item->headers, [$item->quantities]],
      [
        'log',
        {
          content_type => 'application/vnd.sentry.items.log+json',
          item_count => 1,
        },
        [
          [Sentry::Internal::DataCategory::LOG_ITEM, 1],
          [
            Sentry::Internal::DataCategory::LOG_BYTE,
            length $item->serialize =~ s/\A.*\n//r,
          ],
        ],
      ];
  };

  it 'makes no batch of other types' => sub {
    ok !eval {
      Sentry::Envelope::Item->for_batch(event => []);
      1;
    };
    is $@, "No batch item type event\n";
  };
};

# As the sender process gets it
describe 'Sentry::Envelope->parse' => sub {
  my $original = Sentry::Envelope->new(headers => { event_id => 'abc' })
    ->add_item(Sentry::Envelope::Item->for_spans([{}, {}]))
    ->add_item(
      Sentry::Envelope::Item->new(
        type => Sentry::Internal::ItemType::ATTACHMENT,
        headers => { filename => 'a.txt' },
        payload => "line\nline",
      ),
    )
    ->add_item(
      Sentry::Envelope::Item->new(
        type => Sentry::Internal::ItemType::CLIENT_REPORT,
        payload => { discarded_events => [] },
      ),
    );
  my $bytes = $original->serialize;
  my $parsed = Sentry::Envelope->parse($bytes);

  it 'keeps the payloads as bytes, sent exactly as they came' => sub {
    is_deeply
      [
        $parsed->headers,
        [map { [$_->type, $_->headers, $_->payload] } $parsed->items->@*],
        $parsed->serialize,
      ],
      [
        { event_id => 'abc' },
        [
          [
            span => {
              content_type => 'application/vnd.sentry.items.span.v2+json',
              item_count => 2,
            },
            '{"items":[{},{}],"version":2}',
          ],
          [attachment => { filename => 'a.txt' }, "line\nline"],
          [client_report => {}, { discarded_events => [] }],
        ],
        $bytes,
      ];
  };

  it 'counts the spans of an item it keeps as bytes' => sub {
    is_deeply [$parsed->items->[0]->quantities],
      [[Sentry::Internal::DataCategory::SPAN, 2]];
  };

  it 'dies on truncated input' => sub {
    ok !eval {
      Sentry::Envelope->parse(substr $bytes, 0, -20);
      1;
    };
  };
};

runtests;
