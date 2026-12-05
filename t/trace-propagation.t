use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny     qw(capture_stderr);
use Local::LinearTime qw(linear_ok);
use Local::Sent       qw(payloads_sent);
use Sentry::Client;
use Sentry::SDK;
use Sentry::Tracing::Baggage qw(sentry_entries with_sentry_entries);
use Sentry::Tracing::PropagationContext;
use Sentry::Transport::Memory;
use Sentry::Web::Request;
use Sentry::Web::RequestData::Env;

use constant TRACE_ID => '771a43a4192642f0b136d5159a501700';
use constant SPAN_ID  => 'b0e6f15b45c36b12';
use constant DSN      => 'https://public@o42.ingest.example.com/1';

# An incoming baggage header of a head running another release
use constant
  INCOMING_BAGGAGE => join ',',
  'other=1',          'sentry-trace_id=' . TRACE_ID, 'sentry-public_key=public',
  'sentry-org_id=42', 'sentry-release=head%401.0', 'sentry-environment=prod',
  'sentry-transaction=GET%20%2Fhead', 'sentry-sample_rate=0.25',
  'sentry-sample_rand=0.123456',      'sentry-sampled=true';
use constant INCOMING_CONTEXT => {
  trace_id    => TRACE_ID,
  public_key  => 'public',
  org_id      => '42',
  release     => 'head@1.0',
  environment => 'prod',
  transaction => 'GET /head',
  sample_rate => '0.25',
  sample_rand => '0.123456',
  sampled     => 'true',
};

sub incoming (%args) {
  return Sentry::Tracing::PropagationContext->from_incoming(%args);
}

# The data of a propagation context that matters for the trace
sub summary ($context) {
  return $context
    && { trace_id => $context->trace_id->to_string,
      parent_span_id => $context->parent_span_id
      && $context->parent_span_id->to_string,
      parent_sampled => $context->parent_sampled,
    };
}

my $transport;

sub init (%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({
    dsn         => DSN,
    transport   => $transport,
    release     => '2.0',
    environment => 'staging',
    %options,
  });
  return;
}

sub envelopes_of ($type) {
  return [grep { $_->items->[0]->type eq $type } $transport->envelopes->@*];
}

describe 'Sentry::Tracing::Baggage' => sub {
  describe 'sentry_entries()' => sub {
    it 'decodes the entries of Sentry' => sub {
      is_deeply sentry_entries(
            ' other=1;prop=2 , sentry-release=a%2Cb%20%C3%A4 ;meta,'
          . 'sentry-trace_id=abc,malformed,=x,sentry-empty='),
        { release => "a,b \x{e4}", trace_id => 'abc', empty => '' };
    };

    it 'returns nothing for no header' => sub {
      is_deeply [sentry_entries(undef), sentry_entries('')], [{}, {}];
    };

    # Within the 8192 bytes that are read
    it 'parses members in linear time' => sub {
      linear_ok(
        sub ($size) {
          my $member = 'sentry-a=x' . (' ' x $size) . 'y';
          sub { sentry_entries($member) }
        },
        2000
      );
      is_deeply sentry_entries('sentry-a=x' . (' ' x 8100) . 'y'),
        { a => 'x' . (' ' x 8100) . 'y' };
    };

    # https://www.w3.org/TR/baggage/#limits
    it 'reads at most 180 members' => sub {
      my $header = join ',', map {"sentry-m$_=$_"} 1 .. 181;
      is_deeply sentry_entries($header), { map { ("m$_" => $_) } 1 .. 180 };
    };

    it 'reads only the members within the first 8192 bytes' => sub {
      my $first = 'sentry-first=' . ('x' x 8157);
      is_deeply [
        sentry_entries("$first,sentry-second=12345678"),
        sentry_entries("$first,sentry-second=1234567"),
        ],
        [{ first => 'x' x 8157 }, { first => 'x' x 8157, second => '1234567' }];
    };
  };

  describe 'with_sentry_entries()' => sub {
    it 'keeps the entries of others and replaces those of Sentry' => sub {
      is with_sentry_entries(
        'other=1;prop, sentry-release=old,x=2',
        { release => 'new 1,0', trace_id => 'abc' }
        ),
        'other=1;prop,x=2,sentry-release=new%201%2C0,sentry-trace_id=abc';
    };

    it 'encodes UTF-8' => sub {
      is with_sentry_entries(undef, { transaction => "/caf\x{e9}" }),
        'sentry-transaction=%2Fcaf%C3%A9';
    };
  };
};

describe 'Sentry::Tracing::PropagationContext' => sub {
  describe 'from_incoming()' => sub {
    it 'continues a trace with or without sampling decision' => sub {
      is_deeply [
        map { summary(incoming(sentry_trace => $_)) }
          TRACE_ID . '-' . SPAN_ID . '-1',
        TRACE_ID . '-' . SPAN_ID . '-0',
        uc(TRACE_ID) . '-' . SPAN_ID
        ],
        [
          map { {
            trace_id       => TRACE_ID,
            parent_span_id => SPAN_ID,
            parent_sampled => $_
          } } 1,
          0, undef
        ];
    };

    it 'ignores malformed headers' => sub {
      is_deeply [
        map { incoming(sentry_trace => $_) } undef,
        '',
        '1',
        '-1',
        TRACE_ID,
        TRACE_ID . '-',
        substr(TRACE_ID, 1) . '-' . SPAN_ID,
        TRACE_ID . '0-' . SPAN_ID,
        TRACE_ID . '-' . substr(SPAN_ID, 1),
        TRACE_ID . '-' . SPAN_ID . '0',
        TRACE_ID . '-' . SPAN_ID . '-2',
        TRACE_ID . '-' . SPAN_ID . '-1-1',
        ('x' x 32) . '-' . SPAN_ID,
        TRACE_ID . '-' . ('g' x 16),
        TRACE_ID . '_' . SPAN_ID,
        ('0' x 32) . '-' . SPAN_ID,
        TRACE_ID . '-' . ('0' x 16) . '-1',
        ],
        [(undef) x 17];
    };

    it 'freezes the dynamic sampling context of the head' => sub {
      my $client  = Sentry::Client->new(_options => { dsn => DSN });
      my $context = incoming(
        sentry_trace => TRACE_ID . '-' . SPAN_ID . '-1',
        baggage      => INCOMING_BAGGAGE
      );

      is_deeply [$context->dynamic_sampling_context($client),
        $context->sample_rand],
        [INCOMING_CONTEXT, 0.123456];
    };

    it 'adds a sample_rand matching the incoming decision' => sub {
      my @rands = map {
        my $context = incoming(
          sentry_trace => TRACE_ID . '-' . SPAN_ID . "-$_",
          baggage      => 'sentry-sample_rate=0.25,sentry-sample_rand=1.5'
        );
        [
          $context->sample_rand,
          $context->freeze_dynamic_sampling_context(undef)->{sample_rand}
        ];
      } (1, 0) x 50;

      is_deeply [
        grep {
          my ($rand, $string) = $rands[$_]->@*;
          ($_ % 2 ? $rand < 0.25 : $rand >= 0.25)
            || $string ne sprintf('%.6f', $rand)
        } 0 .. $#rands
        ],
        [];
    };

    it 'keeps sample_rand below 1' => sub {
      my $context = incoming(
        sentry_trace => TRACE_ID . '-' . SPAN_ID . '-0',
        baggage      => 'sentry-sample_rate=1'
      );

      is_deeply [
        $context->sample_rand,
        $context->freeze_dynamic_sampling_context(undef)->{sample_rand}
        ],
        [0.999999, '0.999999'];
    };

    it 'ignores baggage of another trace' => sub {
      my $client  = Sentry::Client->new(_options => { dsn => DSN });
      my $context = incoming(
        sentry_trace => TRACE_ID . '-' . SPAN_ID,
        baggage      => 'sentry-trace_id=' . ('a' x 32) . ',sentry-release=x'
      );

      is $context->dynamic_sampling_context($client)->{release}, undef;
    };

    # https://develop.sentry.dev/sdk/foundations/trace-propagation/
    it 'continues traces of other organizations as the spec says' => sub {
      my @cases = (    # incoming, own, strict
        [1,     1,     0], [1,     2,     0], [1, undef, 0], [undef, 1,     0],
        [undef, undef, 0], [1,     1,     1], [1, 2,     1], [1,     undef, 1],
        [undef, 1,     1], [undef, undef, 1],
      );

      is_deeply [
        map {
          my ($incoming, $own, $strict) = $_->@*;
          incoming(
            sentry_trace => TRACE_ID . '-' . SPAN_ID,
            baggage      => defined $incoming ? "sentry-org_id=$incoming" : '',
            org_id       => $own,
            strict       => $strict
            )
            ? 1
            : 0
        } @cases
        ],
        [1, 0, 1, 1, 1, 1, 0, 0, 0, 1];
    };
  };

  it 'hands out copies of the frozen dynamic sampling context' => sub {
    my $client  = Sentry::Client->new(_options => { dsn => DSN });
    my $context = Sentry::Tracing::PropagationContext->new;
    $context->dynamic_sampling_context($client)->{release} = 'changed';

    is_deeply $context->dynamic_sampling_context($client),
      {
        trace_id    => $context->trace_id->to_string,
        public_key  => 'public',
        org_id      => '42',
        environment => 'production',
        sample_rand => sprintf('%.6f', $context->sample_rand),
      };
  };

  # A client could force sampling: sampled, or a tiny sample_rand
  it 'continues the trace but not its sampling, if told so' => sub {
    my $context = incoming(
      sentry_trace   => TRACE_ID . '-' . SPAN_ID . '-1',
      baggage        => INCOMING_BAGGAGE =~ s/0\.123456/0.000001/r,
      org_id         => '42',
      trust_sampling => 0,
    );
    my $client = Sentry::Client->new(_options => { dsn => DSN });

    is_deeply [
      summary($context),
      $context->sample_rand != 0.000001,
      $context->dynamic_sampling_context($client)
      ],
      [
        {
          trace_id       => TRACE_ID,
          parent_span_id => SPAN_ID,
          parent_sampled => undef
        },
        1,
        {
          trace_id    => TRACE_ID,
          public_key  => 'public',
          org_id      => '42',
          environment => 'production',
          sample_rand => sprintf('%.6f', $context->sample_rand),
        },
      ];
  };

  it 'passes on the incoming sampling decision' => sub {
    my @contexts
      = map { incoming(sentry_trace => TRACE_ID . '-' . SPAN_ID . $_) } '-1',
      '-0', '';

    is_deeply [map { $_->to_trace_parent } @contexts],
      [map { TRACE_ID . '-' . $contexts[$_]->span_id . ('-1', '-0', '')[$_] }
        0 .. 2];
  };
};

describe 'Continuing a trace' => sub {
  before each => sub {
    Sentry::Scope->_reset;
  };

  my $continued = sub ($sentry_trace, $baggage = undef) {
    return Sentry::SDK->continue_trace(
      { 'Sentry-Trace' => $sentry_trace, Baggage => $baggage },
      sub ($scope) {
        my $transaction = Sentry::SDK->start_transaction({ name => 'job' });
        Sentry::SDK->get_current_scope->set_span($transaction);
        Sentry::SDK->capture_message('in the trace');
        $transaction->finish;
        return $transaction;
      }
    );
  };

  describe 'sampling' => sub {
    it 'follows the decision of the caller' => sub {
      init(traces_sample_rate => 1);
      my $unsampled = $continued->(TRACE_ID . '-' . SPAN_ID . '-0');
      init(traces_sample_rate => 0);
      my $sampled = $continued->(TRACE_ID . '-' . SPAN_ID . '-1');

      is_deeply [
        map { [$_->sampled, $_->sampling_method, $_->parent_span_id] }
          $unsampled,
        $sampled
        ],
        [[0, 'inheritance', SPAN_ID], [1, 'inheritance', SPAN_ID]];
    };

    it 'decides itself without decision of the caller' => sub {
      init(traces_sample_rate => 1);
      my $transaction = $continued->(TRACE_ID . '-' . SPAN_ID);

      is_deeply [
        $transaction->sampled, $transaction->sampling_method,
        "$transaction->{trace_id}"
        ],
        [1, 'client_rate', TRACE_ID];
    };

    it 'decides itself with trust_incoming_sampling off' => sub {
      my %untrusted = (trust_incoming_sampling => 0);
      init(traces_sample_rate => 0, %untrusted);
      my $forced = $continued->(
        TRACE_ID . '-' . SPAN_ID . '-1',
        'sentry-sample_rand=0.000001,sentry-sampled=true'
      );
      init(traces_sample_rate => 1, %untrusted);
      my $dropped = $continued->(TRACE_ID . '-' . SPAN_ID . '-0');
      my @parents;
      init(
        traces_sampler => sub ($context) {
          push @parents, $context->{parent_sampled};
          return 1;
        },
        %untrusted
      );
      $continued->(TRACE_ID . '-' . SPAN_ID . '-1');

      is_deeply [
        (
          map { [
            $_->sampled,      $_->sampling_method,
            "$_->{trace_id}", $_->parent_span_id
          ] } $forced,
          $dropped
        ),
        \@parents,
        ],
        [
          [0, 'client_rate', TRACE_ID, SPAN_ID],
          [1, 'client_rate', TRACE_ID, SPAN_ID],
          [undef],
        ];
    };

    it 'samples nothing while tracing is disabled' => sub {
      init();
      my $transaction = $continued->(TRACE_ID . '-' . SPAN_ID . '-1');

      is_deeply [$transaction->sampled,
        scalar envelopes_of('transaction')->@*],
        [0, 0];
    };
  };

  describe 'dynamic sampling context' => sub {
    it 'is the incoming one for errors and transactions' => sub {
      init(traces_sample_rate => 1);
      $continued->(TRACE_ID . '-' . SPAN_ID . '-1', INCOMING_BAGGAGE);

      is_deeply [map { $_->headers->{trace} } $transport->envelopes->@*],
        [INCOMING_CONTEXT, INCOMING_CONTEXT];
    };

    it 'is made once without incoming baggage' => sub {
      init(traces_sample_rate => 1);
      my $transaction = $continued->(TRACE_ID . '-' . SPAN_ID . '-1');
      my $expected    = {
        trace_id    => TRACE_ID,
        public_key  => 'public',
        org_id      => '42',
        release     => '2.0',
        environment => 'staging',
        transaction => 'job',
        sample_rate => '1',
        sampled     => 'true',
        sample_rand =>
          sprintf('%.6f', $transaction->propagation_context->sample_rand),
      };

      is_deeply [map { $_->headers->{trace} } $transport->envelopes->@*],
        [$expected, $expected];
    };
  };

  it 'links errors outside of transactions to the incoming trace' => sub {
    init();
    Sentry::SDK->continue_trace(
      { 'sentry-trace' => TRACE_ID . '-' . SPAN_ID . '-0' },
      sub ($) { Sentry::SDK->capture_message('no transaction') }
    );

    my $trace = $transport->events->[0]{contexts}{trace};
    is_deeply [$trace->{trace_id}, $trace->{parent_span_id}],
      [TRACE_ID, SPAN_ID];
  };

  it 'starts a new trace for malformed headers, without complaint' => sub {
    init(traces_sample_rate => 1);
    my $transaction;
    my $stderr = capture_stderr {
      $transaction = $continued->(TRACE_ID . '-' . SPAN_ID . '-x');
    };

    is_deeply [
      "$transaction->{trace_id}" ne TRACE_ID, $transaction->parent_span_id,
      $stderr
      ],
      [!!1, undef, ''];
  };

  it 'takes precedence over the span of the enclosing code' => sub {
    init(traces_sample_rate => 1);
    Sentry::SDK->get_current_scope->set_span(
      Sentry::SDK->start_transaction({ name => 'outer' }));

    my $trace_parent = Sentry::SDK->continue_trace(
      { 'sentry-trace' => TRACE_ID . '-' . SPAN_ID . '-1' },
      sub ($) {
        Sentry::SDK->capture_message('before the transaction');
        return Sentry::SDK->get_traceparent;
      }
    );

    is_deeply [
      $trace_parent =~ /\A(\w+)-\w+-1\z/,
      $transport->events->[0]{contexts}{trace}{trace_id}
      ],
      [TRACE_ID, TRACE_ID];
  };

  it 'reads no CGI variables but headers' => sub {
    init();
    my $scope = Sentry::Scope->new->continue_trace({
      SENTRY_TRACE      => ('a' x 32) . '-' . SPAN_ID,
      HTTP_SENTRY_TRACE => TRACE_ID . '-' . SPAN_ID,
    });

    is $scope->propagation_context->trace_id->to_string, TRACE_ID;
  };

  # Hash order differs between hashes: it must not pick the parent
  it 'reads headers differing in case only in the order of their names' =>
    sub {
      init();
      my %headers = (
        'Sentry-Trace' => TRACE_ID . '-' . SPAN_ID,
        'sentry-trace' => ('a' x 32) . '-' . SPAN_ID,
      );
      my %seen;
      for (1 .. 20) {
        my %copy  = map { ($_ => $headers{$_}) } reverse sort keys %headers;
        my $scope = Sentry::Scope->new->continue_trace(\%copy);
        $seen{ $scope->propagation_context->trace_id->to_string }++;
      }

      is_deeply [keys %seen], [TRACE_ID];
    };

  it 'leaves the name of an unnamed transaction out' => sub {
    init(traces_sample_rate => 1);

    is_deeply [
      sort keys Sentry::SDK->start_transaction({})
        ->dynamic_sampling_context(Sentry::SDK->get_client)
        ->%*
      ],
      [qw(environment org_id public_key release sample_rand sample_rate
        sampled trace_id)];
  };

  it 'is not joined by transactions of other units of work' => sub {
    init(traces_sample_rate => 1);
    my @trace_ids = map { Sentry::SDK->start_transaction({})->trace_id } 1, 2;

    isnt "$trace_ids[0]", "$trace_ids[1]";
  };

  describe 'of a web request' => sub {
    my $request_with = sub (%environment) {
      return Sentry::Web::Request->in_scopes(sub ($) {
        my $request = Sentry::Web::Request->begin(
          data => Sentry::Web::RequestData::Env->new(
            environment => { REQUEST_METHOD => 'GET', %environment }
          ),
          name => 'GET /',
        );
        my $transaction = $request->transaction;
        Sentry::SDK->capture_message('in the request');
        $request->finish(200);
        return $transaction;
      });
    };

    it 'reads the headers of CGI and FastCGI' => sub {
      init(traces_sample_rate => 1);
      my $transaction = $request_with->(
        HTTP_SENTRY_TRACE => TRACE_ID . '-' . SPAN_ID . '-0',
        HTTP_BAGGAGE      => INCOMING_BAGGAGE,
      );

      is_deeply [
        "$transaction->{trace_id}",
        "$transaction->{parent_span_id}",
        $transaction->sampled,
        $transport->events->[0]{contexts}{trace}{trace_id},
        $transport->envelopes->[0]->headers->{trace}
        ],
        [TRACE_ID, SPAN_ID, 0, TRACE_ID, INCOMING_CONTEXT];
    };

    it 'links errors and the transaction without incoming trace' => sub {
      init(traces_sample_rate => 1);
      my $transaction = $request_with->();

      is_deeply [map { $_->{contexts}{trace}{trace_id} }
          payloads_sent($transport)->@*], [("$transaction->{trace_id}") x 2];
    };
  };

  it 'continues the trace of SENTRY_TRACE and SENTRY_BAGGAGE' => sub {
    local $ENV{SENTRY_TRACE}   = TRACE_ID . '-' . SPAN_ID . '-1';
    local $ENV{SENTRY_BAGGAGE} = INCOMING_BAGGAGE;
    init(traces_sample_rate => 0);

    my $transaction = Sentry::SDK->start_transaction({ name => 'worker' });
    is_deeply [
      "$transaction->{trace_id}",
      "$transaction->{parent_span_id}",
      $transaction->sampled,
      $transaction->dynamic_sampling_context(Sentry::SDK->get_client)
      ],
      [TRACE_ID, SPAN_ID, 1, INCOMING_CONTEXT];
  };
};

describe 'get_traceparent() and get_baggage()' => sub {
  before each => sub {
    Sentry::Scope->_reset;
  };

  it 'are of the active span while tracing is enabled' => sub {
    init(traces_sample_rate => 1);
    my $transaction
      = Sentry::SDK->start_transaction({ name => '/users/1', source => 'url' });
    Sentry::SDK->get_current_scope->set_span($transaction);
    my $trace_id = $transaction->trace_id;

    is_deeply [Sentry::SDK->get_traceparent, Sentry::SDK->get_baggage],
      [
        "$trace_id-" . $transaction->span_id . '-1',
        'sentry-environment=staging,sentry-org_id=42,sentry-public_key=public'
        . ',sentry-release=2.0'
        . sprintf(',sentry-sample_rand=%.6f',
          $transaction->propagation_context->sample_rand)
        . ",sentry-sample_rate=1,sentry-sampled=true,sentry-trace_id=$trace_id"
      ];
  };

  it 'are of the incoming trace while tracing is disabled' => sub {
    init();
    Sentry::SDK->continue_trace(
      {
        'sentry-trace' => TRACE_ID . '-' . SPAN_ID . '-1',
        baggage        => INCOMING_BAGGAGE
      },
      sub ($scope) {
        my $span_id = $scope->propagation_context->span_id;
        Sentry::SDK->get_current_scope->set_span(
          Sentry::SDK->start_transaction({ name => 'unsampled' }));

        is_deeply [
          Sentry::SDK->get_traceparent,
          sentry_entries(Sentry::SDK->get_baggage)
          ],
          [TRACE_ID . "-$span_id-1", INCOMING_CONTEXT];
      }
    );
  };

  it 'are undef without client' => sub {
    Sentry::SDK->init({});

    is_deeply [Sentry::SDK->get_traceparent, Sentry::SDK->get_baggage],
      [undef, undef];
  };
};

runtests;
