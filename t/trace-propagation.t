use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture                  qw(stderr_of);
use Local::IncomingTrace            qw(:all);
use Local::Scopes                   qw(fresh_scopes);
use Sentry::Internal::Client::Cores ();
use Sentry::SDK;
use Sentry::Internal::Tracing::Baggage qw(sentry_entries);
use Sentry::Transport::Memory;
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;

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

describe 'Continuing a trace' => sub {
  before each => sub {
    fresh_scopes();
  };

  my $continued = sub ($sentry_trace, $baggage = undef) {
    return Sentry::SDK->continue_trace(
      { 'Sentry-Trace' => $sentry_trace, Baggage => $baggage },
      sub ($scope) {
        my $span = Sentry::SDK->start_span({ name => 'job' });
        Sentry::SDK->capture_message('in the trace');
        $span->end;
        return $span;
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
        [[!!0, 'inheritance', SPAN_ID], [!!1, 'inheritance', SPAN_ID]];
    };

    it 'decides itself without decision of the caller' => sub {
      init(traces_sample_rate => 1);
      my $transaction = $continued->(TRACE_ID . '-' . SPAN_ID);

      is_deeply [
        $transaction->sampled, $transaction->sampling_method,
        "@{[ $transaction->trace_id ]}"
        ],
        [!!1, 'client_rate', TRACE_ID];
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
          push @parents, $context->@{qw(parent_sampled parent_sample_rate)};
          return 1;
        },
        %untrusted
      );
      $continued->(TRACE_ID . '-' . SPAN_ID . '-1', INCOMING_BAGGAGE);

      is_deeply [
        (
          map { [
            $_->sampled,           $_->sampling_method,
            "@{[ $_->trace_id ]}", $_->parent_span_id
          ] } $forced,
          $dropped
        ),
        \@parents,
        ],
        [
          [!!0,   'client_rate', TRACE_ID, SPAN_ID],
          [!!1,   'client_rate', TRACE_ID, SPAN_ID],
          [undef, undef],
        ];
    };

    it 'gives traces_sampler the decision and rate of the caller' => sub {
      my @parents;
      init(
        traces_sampler => sub ($context) {
          push @parents, $context->@{qw(parent_sampled parent_sample_rate)};
          return 0;
        }
      );
      $continued->(TRACE_ID . '-' . SPAN_ID . '-1', INCOMING_BAGGAGE);
      $continued->(TRACE_ID . '-' . SPAN_ID . '-0');
      $continued->(TRACE_ID . '-' . SPAN_ID, 'sentry-sample_rate=often');
      Sentry::SDK->start_span({ name => 'head' })->end;

      is_deeply \@parents, [1, 0.25, 0, undef, undef, undef, undef, undef];
    };

    # What the SDK would take without traces_sampler
    it 'gives traces_sampler the default rate' => sub {
      my @defaults;
      my $sampler = sub ($context) {
        push @defaults, $context->{default_sample_rate};
        return 0;
      };
      for my $rate (0.1, undef) {
        init(traces_sampler => $sampler, traces_sample_rate => $rate);
        $continued->(TRACE_ID . '-' . SPAN_ID . '-1', INCOMING_BAGGAGE);
        $continued->(TRACE_ID . '-' . SPAN_ID . '-1');
        $continued->(TRACE_ID . '-' . SPAN_ID . '-0');
        $continued->(TRACE_ID . '-' . SPAN_ID, INCOMING_BAGGAGE);
        Sentry::SDK->start_span({ name => 'head' })->end;
      }

      is_deeply \@defaults, [0.25, 1, 0, 0.1, 0.1, 0.25, 1, 0, 0, 0];
    };

    # The recipe of the docs of traces_sampler
    it 'inherits the decision with a traces_sampler returning the default'
      . ' rate' => sub {
        init(
          traces_sampler => sub ($context) {
            return $context->{default_sample_rate};
          }
        );
        my @spans = (
          $continued->(TRACE_ID . '-' . SPAN_ID . '-1', INCOMING_BAGGAGE),
          $continued->(
            TRACE_ID . '-' . SPAN_ID . '-0',
            INCOMING_BAGGAGE
            =~ s/sentry-sample_rand=0.123456/sentry-sample_rand=0.3/r
            =~ s/sentry-sampled=true/sentry-sampled=false/r
          ),
          $continued->(TRACE_ID . '-' . SPAN_ID . '-1'),
          $continued->(TRACE_ID . '-' . SPAN_ID . '-0'),
        );

        is_deeply [map { $_->sampled } @spans], [!!1, !!0, !!1, !!0];
      };

    it 'samples nothing while tracing is disabled' => sub {
      init();
      my $transaction = $continued->(TRACE_ID . '-' . SPAN_ID . '-1');

      is_deeply [$transaction->sampled, scalar envelopes_of('span')->@*],
        [!!0, 0];
    };
  };

  describe 'dynamic sampling context' => sub {
    it 'is the incoming one for errors and spans' => sub {
      init(traces_sample_rate => 1);
      $continued->(TRACE_ID . '-' . SPAN_ID . '-1', INCOMING_BAGGAGE);

      is_deeply [map { $_->headers->{trace} } $transport->envelopes->@*],
        [INCOMING_CONTEXT, INCOMING_CONTEXT];
    };

# https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#dsc-specification,
# footnote 4: sample_rand < sample_rate <=> sampled
    it 'takes rate and decision of a traces_sampler overruling the caller' =>
      sub {
        my @contexts;
        for my $case ([0.1, '-1', 'true'], [1, '-0', 'false']) {
          my ($rate, $decision, $sampled) = $case->@*;
          init(traces_sampler => sub ($) {$rate});
          $continued->(
            TRACE_ID . '-' . SPAN_ID . $decision,
            INCOMING_BAGGAGE =~ s/sentry-sampled=true/sentry-sampled=$sampled/r
          );
          push @contexts, envelopes_of('event')->[0]->headers->{trace};
        }

        is_deeply \@contexts,
        [
          { INCOMING_CONTEXT->%*, sample_rate => '0.1', sampled => 'false' },
          { INCOMING_CONTEXT->%*, sample_rate => '1',   sampled => 'true' },
        ];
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

    # E.g. of a proxy that sets sentry- baggage of its own
    it 'is made as without incoming baggage for an incomplete one' => sub {
      init(traces_sample_rate => 1);
      $continued->(
        TRACE_ID . '-' . SPAN_ID . '-1',
        'sentry-environment=prod,sentry-release=x,sentry-sample_rand=0.5'
      );
      my $expected = {
        trace_id    => TRACE_ID,
        public_key  => 'public',
        org_id      => '42',
        release     => '2.0',
        environment => 'staging',
        transaction => 'job',
        sample_rate => '1',
        sampled     => 'true',
        sample_rand => '0.500000',
      };

      is_deeply [map { $_->headers->{trace} } $transport->envelopes->@*],
        [$expected, $expected];
    };

# https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#incoming-trace-without-dsc:
# sampled and rate of the root span's decision, also if an error before it
# froze the context
    it 'takes the decision of the root span after an error before it' => sub {
      init(traces_sample_rate => 0.25);
      my @contexts;
      for my $decision ('-1', '-0') {
        my $root = Sentry::SDK->continue_trace(
          { 'Sentry-Trace' => TRACE_ID . '-' . SPAN_ID . $decision },
          sub ($scope) {
            Sentry::SDK->capture_message('before the root span');
            my $span = Sentry::SDK->start_span({ name => 'job' });
            $span->end;
            return $span;
          }
        );
        my $rand = sprintf '%.6f', $root->propagation_context->sample_rand;
        push @contexts,
          [map { $_->headers->{trace} } $transport->envelopes->@*], $rand;
        $transport->clear;
      }
      my %context = (
        trace_id    => TRACE_ID,
        public_key  => 'public',
        org_id      => '42',
        release     => '2.0',
        environment => 'staging',
      );

      is_deeply \@contexts,
        [
          [
            {
              %context,
              sample_rate => '1',
              sampled     => 'true',
              sample_rand => $contexts[1]
            },
            {
              %context,
              sample_rate => '1',
              sampled     => 'true',
              sample_rand => $contexts[1]
            },
          ],
          $contexts[1],
          [{
            %context,
            sample_rate => '0',
            sampled     => 'false',
            sample_rand => $contexts[3]
          }],
          $contexts[3],
        ];
    };
  };

  it 'links errors outside of spans to the incoming trace' => sub {
    init();
    Sentry::SDK->continue_trace(
      { 'sentry-trace' => TRACE_ID . '-' . SPAN_ID . '-0' },
      sub ($) { Sentry::SDK->capture_message('no span') }
    );

    my $trace = $transport->events->[0]{contexts}{trace};
    is_deeply [$trace->{trace_id}, $trace->{parent_span_id}],
      [TRACE_ID, SPAN_ID];
  };

  it 'starts a new trace for malformed headers, without complaint' => sub {
    init(traces_sample_rate => 1);
    my $transaction;
    my $stderr = stderr_of {
      $transaction = $continued->(TRACE_ID . '-' . SPAN_ID . '-x');
    };

    is_deeply [
      "@{[ $transaction->trace_id ]}" ne TRACE_ID,
      $transaction->parent_span_id,
      $stderr
      ],
      [!!1, undef, ''];
  };

  it 'takes precedence over the span of the enclosing code' => sub {
    init(traces_sample_rate => 1);
    Sentry::SDK->start_span({ name => 'outer' });

    my $trace_parent = Sentry::SDK->continue_trace(
      { 'sentry-trace' => TRACE_ID . '-' . SPAN_ID . '-1' },
      sub ($) {
        Sentry::SDK->capture_message('before the span');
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

  it 'leaves the name of an unnamed root span out' => sub {
    init(traces_sample_rate => 1);

    is_deeply [
      sort keys Sentry::SDK->start_span({ active => !!0 })
        ->dynamic_sampling_context(Sentry::Internal::Client::Cores->current)
        ->%*
      ],
      [qw(environment org_id public_key release sample_rand sample_rate
        sampled trace_id)];
  };

  it 'is not joined by root spans of other units of work' => sub {
    init(traces_sample_rate => 1);
    my @trace_ids = map {
      Sentry::SDK->start_span({ parent_span => undef, active => !!0 })
        ->trace_id
    } 1, 2;

    isnt "$trace_ids[0]", "$trace_ids[1]";
  };

  # Spec: foundations/trace-propagation/#strict-trace-continuation
  describe 'of another organization' => sub {
    my sub continued_trace_ids (%options) {
      init(traces_sample_rate => 1, %options);
      my $baggage_without_org = INCOMING_BAGGAGE =~ s/,sentry-org_id=42//r;
      return [
        map {
          $continued->(TRACE_ID . '-' . SPAN_ID . '-1', $_)->trace_id eq
            TRACE_ID
        } INCOMING_BAGGAGE,
        $baggage_without_org
      ];
    }

    it 'is continued only for the org_id of the options, else of the DSN' =>
      sub {
        is_deeply [
          continued_trace_ids(),
          continued_trace_ids(org_id => '7'),
          continued_trace_ids(org_id => '42', dsn => DSN =~ s/o42\.//r),
          continued_trace_ids(strict_trace_continuation => 1),
          continued_trace_ids(org_id => '7', strict_trace_continuation => 1),
        ],
        [[!!1, !!1], [!!0, !!1], [!!1, !!1], [!!1, !!0], [!!0, !!0],];
      };
  };

  describe 'of a web request' => sub {
    my $request_with = sub (%environment) {
      return Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $request = Sentry::Instrumentation::Web::Request->begin(
          data => Sentry::Instrumentation::Web::RequestData::Env->new(
            environment => { REQUEST_METHOD => 'GET', %environment }
          ),
          name => 'GET /',
        );
        my $transaction = $request->span;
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
        "@{[ $transaction->trace_id ]}",
        "@{[ $transaction->parent_span_id ]}",
        $transaction->sampled,
        $transport->events->[0]{contexts}{trace}{trace_id},
        $transport->envelopes->[0]->headers->{trace}
        ],
        [TRACE_ID, SPAN_ID, !!0, TRACE_ID, INCOMING_CONTEXT];
    };

    it 'links errors and the root span without incoming trace' => sub {
      init(traces_sample_rate => 1);
      my $span = $request_with->();

      is_deeply [
        $transport->events->[0]{contexts}{trace}{trace_id},
        $transport->root_spans->[0]{trace_id}
        ],
        [("@{[ $span->trace_id ]}") x 2];
    };
  };

  it 'continues the trace of SENTRY_TRACE and SENTRY_BAGGAGE' => sub {
    local $ENV{SENTRY_TRACE}   = TRACE_ID . '-' . SPAN_ID . '-1';
    local $ENV{SENTRY_BAGGAGE} = INCOMING_BAGGAGE;
    init(traces_sample_rate => 0);

    my $transaction = Sentry::SDK->start_span({ name => 'worker' });
    is_deeply [
      "@{[ $transaction->trace_id ]}",
      "@{[ $transaction->parent_span_id ]}",
      $transaction->sampled,
      $transaction->dynamic_sampling_context(
        Sentry::Internal::Client::Cores->current
      )
      ],
      [TRACE_ID, SPAN_ID, !!1, INCOMING_CONTEXT];
  };
};

describe 'get_traceparent() and get_baggage()' => sub {
  before each => sub {
    fresh_scopes();
  };

  it 'are of the active span while tracing is enabled' => sub {
    init(traces_sample_rate => 1);
    my $transaction = Sentry::SDK->start_span({
      name       => '/users/1',
      attributes => { 'sentry.segment.name.source' => 'url' }
    });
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
        Sentry::SDK->start_span({ name => 'unsampled' });

        is_deeply [
          Sentry::SDK->get_traceparent,
          sentry_entries(Sentry::SDK->get_baggage)
          ],
          [TRACE_ID . "-$span_id-1", INCOMING_CONTEXT];
      }
    );
  };

  # Spec: foundations/trace-propagation/#spec-default-propagation
  describe 'without span' => sub {
    my $own_trace = sub () {
      my $trace = Sentry::SDK->get_isolation_scope->propagation_context;
      return (
        "@{[ $trace->trace_id ]}-@{[ $trace->span_id ]}",
        {
          trace_id    => "@{[ $trace->trace_id ]}",
          public_key  => 'public',
          org_id      => '42',
          release     => '2.0',
          environment => 'staging',
          sample_rand => sprintf('%.6f', $trace->sample_rand),
        }
      );
    };
    my $deferred_baggage = join ',', 'sentry-trace_id=' . TRACE_ID,
      'sentry-public_key=' . HEAD_PUBLIC_KEY, 'sentry-org_id=42',
      'sentry-release=head%401.0', 'sentry-environment=prod',
      'sentry-sample_rate=0.25',   'sentry-sample_rand=0.654321';
    my $propagated = sub () {
      my $baggage = Sentry::SDK->get_baggage;
      Sentry::SDK->capture_message('error');
      return [
        Sentry::SDK->get_traceparent,
        sentry_entries($baggage),
        envelopes_of('event')->[0]->headers->{trace}
      ];
    };

    it 'leave the decision of a new trace to the receiver without tracing' =>
      sub {
        init();
        my ($trace_parent, $context) = $own_trace->();

        is_deeply $propagated->(), [$trace_parent, $context, $context];
      };

    it 'decide a new trace negatively with traces_sample_rate 0' => sub {
      init(traces_sample_rate => 0);
      my ($trace_parent, $context) = $own_trace->();
      my %negative = ($context->%*, sample_rate => '0', sampled => 'false');

      is_deeply $propagated->(), ["$trace_parent-0", \%negative, \%negative];
    };

    it
      'decide an incoming deferred trace negatively with traces_sample_rate 0'
      => sub {
        init(traces_sample_rate => 0);
        Sentry::SDK->continue_trace(
          {
            'sentry-trace' => TRACE_ID . '-' . SPAN_ID,
            baggage        => $deferred_baggage
          },
          sub ($scope) {
            my %negative = (
              trace_id    => TRACE_ID,
              public_key  => HEAD_PUBLIC_KEY,
              org_id      => '42',
              release     => 'head@1.0',
              environment => 'prod',
              sample_rand => '0.654321',
              sample_rate => '0',
              sampled     => 'false',
            );

            is_deeply $propagated->(),
            [
              TRACE_ID . '-' . $scope->propagation_context->span_id . '-0',
              \%negative, \%negative
            ];
          }
        );
      };

    it 'pass on the decision of the caller with traces_sample_rate 0' => sub {
      init(traces_sample_rate => 0);
      Sentry::SDK->continue_trace(
        {
          'sentry-trace' => TRACE_ID . '-' . SPAN_ID . '-1',
          baggage        => INCOMING_BAGGAGE
        },
        sub ($scope) {
          is_deeply $propagated->(),
            [
              TRACE_ID . '-' . $scope->propagation_context->span_id . '-1',
              INCOMING_CONTEXT, INCOMING_CONTEXT
            ];
        }
      );
    };

    # A traces_sampler decides root spans by what they are: without one,
    # nothing is decided
    it 'leave the decision to the receiver with a traces_sampler' => sub {
      init(traces_sample_rate => 0, traces_sampler => sub {0});
      my ($trace_parent, $context) = $own_trace->();
      my %rated = ($context->%*, sample_rate => '0');

      is_deeply $propagated->(), [$trace_parent, \%rated, \%rated];
    };
  };

  it 'are undef without client' => sub {
    Sentry::SDK->init({});

    is_deeply [Sentry::SDK->get_traceparent, Sentry::SDK->get_baggage],
      [undef, undef];
  };
};

runtests;
