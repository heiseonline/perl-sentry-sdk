use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::IncomingTrace qw(:all);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Local::Result qw(is_result);
use Sentry::Result;
use Sentry::Internal::Tracing::PropagationContext;

use constant PROPAGATION_CONTEXT => 'Sentry::Internal::Tracing::PropagationContext';

# What a head's baggage has at least
use constant HEAD_BAGGAGE =>
  'sentry-trace_id=' . TRACE_ID . ',sentry-public_key=' . HEAD_PUBLIC_KEY;

# The context of a trace that is continued
sub incoming(%args) {
  return PROPAGATION_CONTEXT->from_incoming(%args)->value;
}

use constant Result => 'Sentry::Result';

use constant {
  NO_HEADER => Sentry::Internal::Tracing::PropagationContext::NO_HEADER,
  INVALID_HEADER => Sentry::Internal::Tracing::PropagationContext::INVALID_HEADER,
  FOREIGN_ORG => Sentry::Internal::Tracing::PropagationContext::FOREIGN_ORG,
};

# The data of a propagation context that matters for the trace
sub summary($context) {
  return $context && {
    trace_id => $context->trace_id->to_string,
    parent_span_id =>
      $context->parent_span_id && $context->parent_span_id->to_string,
    parent_sampled => $context->parent_sampled,
  };
}

describe 'Sentry::Internal::Tracing::PropagationContext' => sub {
  describe 'from_incoming()' => sub {
    it 'continues a trace with or without sampling decision' => sub {
      is_deeply
        [
          map { summary(incoming(sentry_trace => $_)) }
            TRACE_ID . '-' . SPAN_ID . '-1',
            TRACE_ID . '-' . SPAN_ID . '-0',
            uc(TRACE_ID) . '-' . SPAN_ID,
        ],
        [
          map {
            {
              trace_id => TRACE_ID,
              parent_span_id => SPAN_ID,
              parent_sampled => $_,
            }
          } 1, 0, undef,
        ];
    };

    it 'tells why it ignores missing or malformed headers' => sub {
      my @invalid = (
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
      );

      is_result
        [
          map { PROPAGATION_CONTEXT->from_incoming(sentry_trace => $_) }
            undef,
            '',
            @invalid,
            'x' x 101,
        ],
        [
          (Result->fail(NO_HEADER)) x 2,
          (map { Result->fail(INVALID_HEADER, $_) } @invalid),
          Result->fail(INVALID_HEADER, ('x' x 97) . '...'),
        ];
    };

    it 'freezes the dynamic sampling context of the head' => sub {
      my $client = Sentry::Client->new(options => { dsn => DSN });
      my $context = incoming(
        sentry_trace => TRACE_ID . '-' . SPAN_ID . '-1',
        baggage => INCOMING_BAGGAGE,
      );

      is_deeply
        [
          $context->dynamic_sampling_context(
            Sentry::Internal::Client::Cores->of($client),
          ),
          $context->sample_rand,
        ],
        [INCOMING_CONTEXT, 0.123456];
    };

    it 'adds a sample_rand matching the incoming decision' => sub {
      my @rands = map {
        my $context = incoming(
          sentry_trace => TRACE_ID . '-' . SPAN_ID . "-$_",
          baggage =>
            HEAD_BAGGAGE .
            ',sentry-sample_rate=0.25' .
            ',sentry-sample_rand=1.5',
        );
        [
          $context->sample_rand,
          $context->freeze_dynamic_sampling_context(undef)->{sample_rand},
        ];
      } (1, 0) x 50;

      is_deeply
        [
          grep {
            my ($rand, $string) = $rands[$_]->@*;
            ($_ % 2 ? $rand < 0.25 : $rand >= 0.25) ||
              $string ne sprintf('%.6f', $rand);
          } 0 .. $#rands,
        ],
        [];
    };

    it 'keeps sample_rand below 1' => sub {
      my $context = incoming(
        sentry_trace => TRACE_ID . '-' . SPAN_ID . '-0',
        baggage => HEAD_BAGGAGE . ',sentry-sample_rate=1',
      );

      is_deeply
        [
          $context->sample_rand,
          $context->freeze_dynamic_sampling_context(undef)->{sample_rand},
        ],
        [0.999999, '0.999999'];
    };

    it 'ignores baggage of another trace' => sub {
      my $client = Sentry::Client->new(options => { dsn => DSN });
      my $context = incoming(
        sentry_trace => TRACE_ID . '-' . SPAN_ID,
        baggage => 'sentry-trace_id=' . ('a' x 32) . ',sentry-release=x',
      );

      is
        $context->dynamic_sampling_context(
          Sentry::Internal::Client::Cores->of($client),
        )->{release},
        undef;
    };

    # Relay rejects spans whose context lacks either
    it 'makes its own dynamic sampling context instead of one without' .
      ' valid trace_id or public_key' => sub {
      my $client = Sentry::Client->new(options => { dsn => DSN });
      my $context_of = sub ($baggage) {
        return incoming(
          sentry_trace => TRACE_ID . '-' . SPAN_ID . '-1',
          baggage => $baggage,
        )->dynamic_sampling_context(
          Sentry::Internal::Client::Cores->of($client),
        );
      };
      my $own = {
        trace_id => TRACE_ID,
        public_key => 'public',
        org_id => '42',
        environment => 'production',
        sample_rate => '1',
        sampled => 'true',
        sample_rand => '0.123456',
      };

      is_deeply
        [
          $context_of->(INCOMING_BAGGAGE =~ s/,sentry-trace_id=\w+//r),
          $context_of->(INCOMING_BAGGAGE =~ s/,sentry-public_key=\w+//r),
          $context_of->(INCOMING_BAGGAGE =~ s/(sentry-public_key=)\w+/$1/r),
          $context_of->(INCOMING_BAGGAGE =~ s/(sentry-public_key=\w+)/$1x/r),
          $context_of->(
            INCOMING_BAGGAGE =~ s/(sentry-public_key=)\w/$1%C3%A4/r,
          ),
        ],
        [($own) x 5];
    };

    it 'passes on an incoming trace_id in lower case' => sub {
      my $client = Sentry::Client->new(options => { dsn => DSN });
      my $context = incoming(
        sentry_trace => TRACE_ID . '-' . SPAN_ID . '-1',
        baggage => INCOMING_BAGGAGE =~ s/(sentry-trace_id=)(\w+)/$1\U$2/r,
      );

      is_deeply
        $context->dynamic_sampling_context(
          Sentry::Internal::Client::Cores->of($client),
        ),
        INCOMING_CONTEXT;
    };

    # https://develop.sentry.dev/sdk/foundations/trace-propagation/
    it 'continues traces of other organizations as the spec says' => sub {
      my @cases = (
        # incoming, own, strict
        [1, 1, 0],
        [1, 2, 0],
        [1, undef, 0],
        [undef, 1, 0],
        [undef, undef, 0],
        [1, 1, 1],
        [1, 2, 1],
        [1, undef, 1],
        [undef, 1, 1],
        [undef, undef, 1],
      );

      is_result
        [
          map {
            my ($incoming, $own, $strict) = $_->@*;
            my $result = PROPAGATION_CONTEXT->from_incoming(
              sentry_trace => TRACE_ID . '-' . SPAN_ID,
              baggage => defined $incoming ? "sentry-org_id=$incoming" : '',
              org_id => $own,
              strict => $strict,
            );
            $result->is_ok ? 'continued' : $result;
          } @cases,
        ],
        [
          'continued',
          Result->fail(FOREIGN_ORG, 'org_id 1, own 2'),
          'continued',
          'continued',
          'continued',
          'continued',
          Result->fail(FOREIGN_ORG, 'org_id 1, own 2'),
          Result->fail(FOREIGN_ORG, 'org_id 1, own unknown'),
          Result->fail(FOREIGN_ORG, 'org_id unknown, own 1'),
          'continued',
        ];
    };
  };

  it 'hands out copies of the frozen dynamic sampling context' => sub {
    my $client = Sentry::Client->new(options => { dsn => DSN });
    my $context = Sentry::Internal::Tracing::PropagationContext->new;
    $context->dynamic_sampling_context(Sentry::Internal::Client::Cores->of($client))->{release} =
      'changed';

    is_deeply
      $context->dynamic_sampling_context(
        Sentry::Internal::Client::Cores->of($client),
      ),
      {
        trace_id => $context->trace_id->to_string,
        public_key => 'public',
        org_id => '42',
        environment => 'production',
        sample_rand => sprintf('%.6f', $context->sample_rand),
      };
  };

  # A client could force sampling: sampled, or a tiny sample_rand
  it 'continues the trace but not its sampling, if told so' => sub {
    my $context = incoming(
      sentry_trace => TRACE_ID . '-' . SPAN_ID . '-1',
      baggage => INCOMING_BAGGAGE =~ s/0\.123456/0.000001/r,
      org_id => '42',
      trust_sampling => 0,
    );
    my $client = Sentry::Client->new(options => { dsn => DSN });

    is_deeply
      [
        summary($context),
        $context->sample_rand != 0.000001,
        $context->dynamic_sampling_context(
          Sentry::Internal::Client::Cores->of($client),
        ),
      ],
      [
        {
          trace_id => TRACE_ID,
          parent_span_id => SPAN_ID,
          parent_sampled => undef,
        },
        1,
        {
          trace_id => TRACE_ID,
          public_key => 'public',
          org_id => '42',
          environment => 'production',
          sample_rand => sprintf('%.6f', $context->sample_rand),
        },
      ];
  };

  it 'passes on the incoming sampling decision' => sub {
    my $client = Sentry::Client->new(options => {
      dsn => DSN,
      traces_sample_rate => 0.5,
    });
    my $core = Sentry::Internal::Client::Cores->of($client);
    my @contexts = map {
      incoming(sentry_trace => TRACE_ID . '-' . SPAN_ID . $_)
    } '-1', '-0', '';

    is_deeply [map { $_->to_trace_parent($core) } @contexts],
      [
        map {
          TRACE_ID . '-' . $contexts[$_]->span_id . ('-1', '-0', '')[$_]
        } 0 .. 2,
      ];
  };

  # Spec: foundations/trace-propagation/#spec-default-propagation
  it 'decides negatively only with traces_sample_rate 0 alone' => sub {
    my %decided_by = (
      'no tracing' => {},
      'rate 0' => { traces_sample_rate => 0 },
      'rate 0.5' => { traces_sample_rate => 0.5 },
      'rate 0 and sampler' => {
        traces_sample_rate => 0,
        traces_sampler => sub { 0 },
      },
    );
    my $context = Sentry::Internal::Tracing::PropagationContext->new;

    is_deeply
      {
        map {
          my $client = Sentry::Client->new(options => {
            dsn => DSN,
            $decided_by{$_}->%*,
          });
          (
            $_ => $context->outgoing_sampled(
              Sentry::Internal::Client::Cores->of($client),
            ),
          );
        } keys %decided_by,
      },
      {
        'no tracing' => undef,
        'rate 0' => !!0,
        'rate 0.5' => undef,
        'rate 0 and sampler' => undef,
      };
  };
};

runtests;
