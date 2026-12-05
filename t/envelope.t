use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Match qw(is_matching iso_timestamp);
use Mock::Sentry::Sender;
use Sentry::JSON 'encode_json';
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Envelope::Item;

my $dsn = Sentry::DSN->parse('https://public:secret@sentry.example.com/42');
my %sdk = (name => 'sentry.perl', version => '2.0.0');

describe 'Sentry::Envelope' => sub {
  describe 'for_event()' => sub {
    it 'wraps an error event' => sub {
      my $event = {
        event_id => 'abc',
        message  => 'hi',
        sdk      => { %sdk, integrations => ['Foo'] },
      };
      my $envelope = Sentry::Envelope->for_event($event, $dsn);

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
    it 'carries the dynamic sampling context of the trace as it is' => sub {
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
      my $envelope = Sentry::Envelope->for_event(
        {
          event_id    => 'abc',
          type        => 'transaction',
          transaction => '/users',
          release     => '1.0',
          environment => 'production',
          contexts    => { trace => { trace_id => 'trace', span_id => 's' } },
        },
        $dsn,
        {%context}
      );

      is_deeply [$envelope->headers, $envelope->items->[0]->type],
        [
          {
            event_id => 'abc',
            dsn      => 'https://public@sentry.example.com/42',
            trace    => \%context,
          },
          'transaction'
        ];
    };

    it 'adds what is known of the trace to errors' => sub {
      my $envelope = Sentry::Envelope->for_event(
        {
          event_id => 'abc',
          contexts => { trace => { trace_id => 'trace' } }
        },
        $dsn
      );

      is_deeply $envelope->headers->{trace},
        { trace_id => 'trace', public_key => 'public' };
    };
  };

  describe 'serialize()' => sub {
    it 'writes headers, item headers with byte lengths and payloads' => sub {
      my $envelope
        = Sentry::Envelope->new(headers => { event_id => 'abc' })
        ->add_item(Sentry::Envelope::Item->new(
          type    => 'event',
          payload => { message => "\x{263a}\nline" }
        ))
        ->add_item(Sentry::Envelope::Item->new(
          type    => 'attachment',
          headers => { filename => 'a.txt' },
          payload => "raw\nbytes",
        ));

      my $serialized = $envelope->serialize;
      my ($header)   = split /\n/, $serialized;
      my $json       = encode_json({ message => "\x{263a}\nline" });

      is_deeply [
        !!(
          Sentry::JSON::decode_json($header)->{sent_at}
          =~ /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/
        ),
        substr($serialized, length $header),
        ],
        [
          !!1,
          "\n"
          . encode_json({ type => 'event', length => length $json }) . "\n"
          . $json . "\n"
          . encode_json(
            { filename => 'a.txt', type => 'attachment', length => 9 }
          )
          . "\nraw\nbytes"
        ];
    };

    it 'can be parsed' => sub {
      my $event    = { event_id => 'abc', message => 'hi' };
      my $envelope = Sentry::Envelope->for_event($event, $dsn);

      my $parsed = Mock::Sentry::Sender::parse_envelope($envelope->serialize);

      is_matching $parsed,
        {
          header => {
            event_id => 'abc',
            dsn      => 'https://public@sentry.example.com/42',
            sent_at  => iso_timestamp(),
          },
          items => [{
            header => { type => 'event', length => length encode_json($event) },
            payload => $event,
          }],
        };
    };
  };

  describe 'remove_items()' => sub {
    it 'removes and returns the matching items' => sub {
      my @items
        = map { Sentry::Envelope::Item->new(type => $_) } qw(event transaction);
      my $envelope = Sentry::Envelope->new(items => [@items]);

      my @removed
        = $envelope->remove_items(sub ($item) { $item->type eq 'transaction' });

      is_deeply [\@removed, $envelope->items], [[$items[1]], [$items[0]]];
    };
  };
};

describe 'Sentry::Envelope::Item' => sub {
  it 'maps item types to rate limit categories' => sub {
    is_deeply [map { Sentry::Envelope::Item->new(type => $_)->category }
        qw(event transaction attachment check_in client_report log unknown)],
      [qw(error transaction attachment monitor internal log_item default)];
  };
};

# As the sender process gets it
describe 'Sentry::Envelope->parse' => sub {
  my $original
    = Sentry::Envelope->new(headers => { event_id => 'abc' })
    ->add_item(Sentry::Envelope::Item->new(
      type    => 'transaction',
      payload => { timestamp => 1733212345.5, spans => [{}, {}] },
    ))
    ->add_item(Sentry::Envelope::Item->new(
      type    => 'attachment',
      headers => { filename => 'a.txt' },
      payload => "line\nline",
    ))
    ->add_item(Sentry::Envelope::Item->new(
      type    => 'client_report',
      payload => { discarded_events => [] },
    ));
  my $bytes  = $original->serialize;
  my $parsed = Sentry::Envelope->parse($bytes);
  my $strip  = sub ($serialized) { $serialized =~ s/"sent_at":"[^"]+"//r };

  it 'keeps the payloads as bytes, sent exactly as they came' => sub {
    is_deeply [
      $parsed->headers,
      [map { [$_->type, $_->headers, $_->payload] } $parsed->items->@*],
      $strip->($parsed->serialize),
      ],
      [
        { event_id => 'abc' },
        [
          [transaction   => {}, '{"spans":[{},{}],"timestamp":1733212345.5}'],
          [attachment    => { filename => 'a.txt' }, "line\nline"],
          [client_report => {}, { discarded_events => [] }],
        ],
        $strip->($bytes)
      ];
  };

  it 'counts the spans of a transaction it keeps as bytes' => sub {
    is_deeply { $parsed->items->[0]->quantities },
      { transaction => 1, span => 3 };
  };

  it 'dies on truncated input' => sub {
    ok !eval { Sentry::Envelope->parse(substr $bytes, 0, -20); 1 };
  };
};

runtests;
