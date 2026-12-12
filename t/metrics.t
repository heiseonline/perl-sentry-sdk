use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture  qw(stderr_of);
use Local::Recorded qw(discards);
use Local::Scopes   qw(fresh_scopes);
use Sentry::Envelope::Item;
use Sentry::Internal::DataCategory ();
use Sentry::Internal::JSON         qw(decode_json encode_json false);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Sentry::Unit;
use Sys::Hostname qw(hostname);
use Time::Piece   ();

# Like DateTime
package Local::HiresEpoch {
  sub new         ($class, $epoch) { return bless { epoch => $epoch }, $class }
  sub hires_epoch ($self)          { return $self->{epoch} }
  sub epoch       ($self)          { return int $self->{epoch} }
}

# Like Time::Moment
package Local::Epoch {
  sub new   ($class, $epoch) { return bless { epoch => $epoch }, $class }
  sub epoch ($self)          { return $self->{epoch} }
}

my $transport;

sub init (%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({ transport => $transport, %options });
  return;
}

# The metrics sent, flushed first
sub sent_metrics () {
  Sentry::SDK->flush;
  return [map { decode_json(encode_json($_->payload))->{items}->@* }
    grep { $_->type eq 'trace_metric' }
    map { $_->items->@* } $transport->envelopes->@*];
}

sub string ($value) { return { type => 'string', value => $value } }

sub trace_id () {
  return
    Sentry::Scope->get_isolation_scope->propagation_context->trace_id
    ->to_string;
}

describe 'Sentry::SDK->metrics' => sub {
  before each => sub {
    fresh_scopes();
    init();
  };

  it 'sends counters, gauges and distributions with the default attributes' =>
    sub {
      my $clock   = Sentry::Test::Clock->freeze(1_767_225_600);
      my $metrics = Sentry::SDK->metrics;
      $metrics->count('orders');
      $metrics->gauge('queue.length', 3, { attributes => { queue => 'mail' } });
      $metrics->distribution('response.time', 12.5,
        { unit => 'millisecond', timestamp => 1_700_000_000 });

      my %defaults = (
        'sentry.sdk.name'     => string('sentry.perl'),
        'sentry.sdk.version'  => string("$Sentry::SDK::VERSION"),
        'sentry.environment'  => string('production'),
        'server.address'      => string(hostname()),
        'sentry.is_localhost' => { type => 'boolean', value => false },
      );
      my $sequence = sub ($number) {
        return ('sentry.timestamp.sequence' =>
          { type => 'integer', value => $number });
      };
      is_deeply sent_metrics,
      [
        {
          timestamp  => 1_767_225_600,
          type       => 'counter',
          name       => 'orders',
          value      => 1,
          trace_id   => trace_id,
          attributes => { %defaults, $sequence->(0) },
        },
        {
          timestamp  => 1_767_225_600,
          type       => 'gauge',
          name       => 'queue.length',
          value      => 3,
          trace_id   => trace_id,
          attributes => { %defaults, $sequence->(1), queue => string('mail') },
        },
        {
          timestamp  => 1_700_000_000,
          type       => 'distribution',
          name       => 'response.time',
          value      => 12.5,
          unit       => 'millisecond',
          trace_id   => trace_id,
          attributes => { %defaults, $sequence->(2) },
        },
      ];
    };

  # https://develop.sentry.dev/sdk/telemetry/metrics/#metrics-module: Perl
  # has no date and time type of its own, so epoch seconds, and the objects
  # of the usual modules
  it 'takes the timestamp as epoch seconds or date and time object' => sub {
    my @timestamps = (
      1_700_000_000.25,
      '1700000000',
      scalar Time::Piece::gmtime(1_700_000_000),
      Local::HiresEpoch->new(1_700_000_000.5),
      Local::Epoch->new(1_700_000_000),
    );
    Sentry::SDK->metrics->count('a', 1, { timestamp => $_ }) for @timestamps;

    is_deeply [map { $_->{timestamp} } sent_metrics->@*],
      [
        1_700_000_000.25, 1_700_000_000, 1_700_000_000, 1_700_000_000.5,
        1_700_000_000
      ];
  };

  it 'records a metric with an invalid timestamp now, with a warning' => sub {
    my $clock  = Sentry::Test::Clock->freeze(1_767_225_600);
    my $stderr = stderr_of {
      Sentry::SDK->metrics->count('a', 1, { timestamp => $_ })
        for 'yesterday', -1, 9**9**9, [], Local::Epoch->new('soon'),
        Local::Epoch->new(sub { die "broken\n" });
    };

    is_deeply [[map { $_->{timestamp} } sent_metrics->@*], $stderr], [
      [(1_767_225_600) x 6],
      join '',
      map {
            "[Sentry] WARNING: Sentry::Metrics: ignoring timestamp $_, neither"
          . " epoch seconds nor a date and time object\n"
      } q{'yesterday'},
      q{'-1'}, q{'Inf'},
      'an ARRAY reference',
      'a Local::Epoch object',
    ];
  };

  # Spec: telemetry/metrics/#debug-logging
  it 'prints what it records with debug' => sub {
    my $stderr = stderr_of {
      init(debug => 1);
      Sentry::SDK->metrics->count('orders', 2);
      Sentry::SDK->metrics->gauge('queue.length', 3.5);
      Sentry::Internal::Logger::logger()->set_debug(0);
    };

    is_deeply [grep {/Sentry::Metrics/} split /\n/, $stderr],
      [
        '[Sentry::Metrics] [counter] orders: 2',
        '[Sentry::Metrics] [gauge] queue.length: 3.5'
      ];
  };

  # Spec: telemetry/metrics/#tracing-association
  it 'is linked to the trace and the active span' => sub {
    init(traces_sample_rate => 1);
    my $span = Sentry::SDK->start_span({ name => 'job' });
    Sentry::SDK->metrics->count('in.span');
    $span->end;
    Sentry::SDK->metrics->count('after');

    is_deeply [map { [$_->@{qw(name trace_id span_id)}] } sent_metrics->@*],
      [
        ['in.span', "@{[ $span->trace_id ]}", "@{[ $span->span_id ]}"],
        ['after',   trace_id(),               undef],
      ];
  };

  # Spec: telemetry/metrics/#user-attributes
  it 'sends the user the application set' => sub {
    Sentry::SDK->set_user(
      { id => 7, username => 'jane', email => 'jane@example.com' });
    Sentry::SDK->metrics->count('logins');
    my ($metric) = sent_metrics->@*;

    is_deeply [map { $metric->{attributes}{$_} }
        qw(user.id user.name user.email)],
      [string('7'), string('jane'), string('jane@example.com')];
  };

  it 'drops values that are no finite number and unknown options' => sub {
    my $stderr = stderr_of {
      Sentry::SDK->metrics->gauge('a', 'many');
      Sentry::SDK->metrics->gauge('b', 9**9**9);
      Sentry::SDK->metrics->gauge('',  1);
      Sentry::SDK->metrics->count('c', 1, { tags => {} });
      Sentry::SDK->metrics->gauge('d');
      Sentry::SDK->metrics->count('e', 1, {}, 'extra');
      Sentry::SDK->metrics->gauge('f', 5, 'ms');
    };

    is_deeply [
      [map { $_->{name} } sent_metrics->@*],
      [split /\n/, $stderr],
      discards(),
      ],
      [
        ['c', 'e', 'f'],
        [
          q{[Sentry] WARNING: Dropping the metric 'a': no finite number as value},
          q{[Sentry] WARNING: Dropping the metric 'b': no finite number as value},
          q{[Sentry] WARNING: Dropping the metric '': no name},
          '[Sentry] WARNING: Sentry::Metrics: ignoring unknown options tags',
          q{[Sentry] WARNING: Dropping the metric 'd': no finite number as value},
          '[Sentry] WARNING: Sentry::Metrics: ignoring 1 extra arguments',
          q{[Sentry] WARNING: Sentry::Metrics: ignoring options 'ms', no hash},
        ],

        # Spec: telemetry/client-reports/#metric-byte-outcomes
        [[invalid => 'trace_metric', 4], [invalid => 'trace_metric_byte', !!1]],
      ];
  };

  it 'passes metrics to before_send_metric, which may change or drop them' =>
    sub {
      my $stderr = stderr_of {
        init(
          before_send_metric => sub ($metric, $hint) {
            die "broken\n" if $metric->{name} eq 'odd';
            return undef   if $metric->{name} eq 'secret';
            $metric->{attributes}{checked} = 'yes';
            return $metric;
          }
        );
        Sentry::SDK->metrics->count($_) for qw(public secret odd);
      };

      is_deeply [
        [map { [$_->{name}, $_->{attributes}{checked}] } sent_metrics->@*],
        [map { [$_->@{qw(reason category)}] } $transport->discarded_events->@*],
        $stderr,
      ],
      [
        [[public => string('yes')]],
        [
          [before_send    => 'trace_metric'],
          [before_send    => 'trace_metric_byte'],
          [callback_error => 'trace_metric'],
          [callback_error => 'trace_metric_byte'],
        ],
        "[Sentry] ERROR: before_send_metric failed, dropping it: broken\n",
      ];
    };

  # Spec: foundations/client/data-collection/#user-set-data-and-scrubbing
  it 'sends the given attributes as they are' => sub {
    Sentry::SDK->metrics->count('logins', 1,
      { attributes => { api_key => 'k-123', method => 'form' } });

    is_deeply [map { [$_->{attributes}->@{qw(api_key method)}] }
        sent_metrics->@*], [[string('k-123'), string('form')]];
  };

  it 'cuts strings of attributes after 100,000 characters' => sub {
    init(max_value_length => 5);
    Sentry::SDK->metrics->count('logins', 1,
      { attributes => { method => 'password', note => 'x' x 100_001 } });

    is_deeply [map { [$_->{attributes}->@{qw(method note)}] }
        sent_metrics->@*],
      [[string('password'), string('x' x 99_997 . '...')]];
  };

  it 'sends cyclic attributes' => sub {
    my %node = (name => 'a');
    $node{children} = [\%node];
    # The SDK would catch a die
    local $SIG{ALRM}
      = sub { print STDERR "endless recursion\n"; POSIX::_exit(1) };
    alarm 5;
    my $sent = eval {
      Sentry::SDK->metrics->count('trees', 1,
        { attributes => { tree => \%node } });
      [map { $_->{attributes}{tree} } sent_metrics->@*];
    };
    alarm 0;

    is_deeply [$@, $sent],
      ['', [string('{"children":["[Circular ~]"],"name":"a"}')]];
  };

  # https://develop.sentry.dev/sdk/telemetry/metrics/#buffering
  it 'sends batches of 100 right away' => sub {
    Sentry::SDK->metrics->count('n') for 1 .. 101;
    my $before_flush = scalar $transport->envelopes->@*;
    my $sent         = scalar sent_metrics->@*;

    is_deeply [$before_flush, $sent, scalar $transport->envelopes->@*],
      [1, 101, 2];
  };

  # https://develop.sentry.dev/sdk/telemetry/metrics/#metrics-module
  it 'captures with the scope given as option' => sub {
    my $scope = Sentry::Scope->get_current_scope->clone;
    $scope->set_attributes(
      { tenant => 'acme', 'sentry.timestamp.sequence' => 42 });
    my $stderr = stderr_of {
      Sentry::SDK->metrics->count('with', 1, { scope => $scope });
      Sentry::SDK->metrics->count('without');
      Sentry::SDK->metrics->count('wrong', 1, { scope => 'scope' });
    };

    is_deeply [
      [
        map { [
          $_->{name},
          $_->{attributes}->@{qw(tenant sentry.timestamp.sequence)}
        ] } sent_metrics->@*
      ],
      $stderr
      ],
      [
        [
          [with    => string('acme'), { type => 'integer', value => 0 }],
          [without => undef,          { type => 'integer', value => 1 }],
          [wrong   => undef,          { type => 'integer', value => 2 }],
        ],
        "[Sentry] WARNING: Sentry::Metrics: ignoring scope 'scope',"
        . " no Sentry::Scope\n",
      ];
  };

  it 'offers constants of the units Sentry supports' => sub {
    Sentry::SDK->metrics->distribution('response.time', 12,
      { unit => Sentry::Unit::MILLISECOND });
    Sentry::SDK->metrics->gauge('pool', 3, { unit => 'connection' });

    is_deeply [map { $_->{unit} } sent_metrics->@*],
      ['millisecond', 'connection'];
  };

  it 'sends envelope items of the trace_metric type, rate limited as such' =>
    sub {
      Sentry::SDK->metrics->count('one');
      sent_metrics;
      my ($item) = map { $_->items->@* } $transport->envelopes->@*;

      is_deeply [$item->headers, $item->category, [$item->quantities]],
      [
        {
          content_type => 'application/vnd.sentry.items.trace-metric+json',
          item_count   => 1
        },
        'trace_metric',
        [
          [Sentry::Internal::DataCategory::TRACE_METRIC, 1],
          [
            Sentry::Internal::DataCategory::TRACE_METRIC_BYTE,
            length encode_json($item->payload)
          ]
        ]
      ];
    };
};

runtests;
