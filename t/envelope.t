# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Mock::Mojo::UserAgent;
use Mojo::JSON 'encode_json';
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

    it 'adds the dynamic sampling context of a transaction' => sub {
      my $envelope = Sentry::Envelope->for_event(
        {
          event_id    => 'abc',
          type        => 'transaction',
          transaction => '/users',
          release     => '1.0',
          environment => 'staging',
          contexts    => { trace => { trace_id => 'trace', span_id => 's' } },
        },
        $dsn,
        { sample_rate => '0.5', sampled => 'true' }
      );

      is_deeply [$envelope->headers, $envelope->items->[0]->type],
        [
          {
            event_id => 'abc',
            dsn      => 'https://public@sentry.example.com/42',
            trace    => {
              trace_id    => 'trace',
              public_key  => 'public',
              release     => '1.0',
              environment => 'staging',
              transaction => '/users',
              sampled     => 'true',
              sample_rate => '0.5',
            },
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
        Mojo::JSON::decode_json($header)->{sent_at}
          =~ /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/ ? 1 : 0,
        substr($serialized, length $header),
        ],
        [
          1,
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

      my $parsed
        = Mock::Mojo::UserAgent::parse_envelope($envelope->serialize);
      delete $parsed->{header}{sent_at};

      is_deeply $parsed,
        {
          header =>
          { event_id => 'abc', dsn => 'https://public@sentry.example.com/42' },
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

runtests;
