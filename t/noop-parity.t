use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use B                               ();
use Local::Capture                  qw(stderr_of);
use Local::Scopes                   qw(fresh_scopes);
use Scalar::Util                    qw(blessed);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Client::NoOp;
use mro ();
use Sentry::Internal::Client::Core;
use Sentry::Logs;
use Sentry::Metrics;
use Sentry::Internal::Client::Core::NoOp;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Severity;
use Sentry::Internal::TransactionSource           ();
use Sentry::Internal::Tracing::PropagationContext ();
use Sentry::Tracing::Span;
use Sentry::Transport::Memory;

# Applications call the SDK whether it was initialized or not (tests,
# commands, a DSN left empty on purpose), and after close at exit. Every
# public function and method must then work as documented, without dying
# or a word on STDERR, and send nothing. The methods are found in the
# symbol table (subs defined in the package) and the POD (sections of
# methods and functions): a new one fails here until it is added.

# The =head2 names of the sections $sections matches, by default those of
# functions and methods
sub documented ($class, $sections = qr/\A(?:CLASS )?(?:METHODS|FUNCTIONS)\z/) {
  my $file = $INC{ ($class =~ s{::}{/}gr) . '.pm' };
  open my $pod, '<', $file or die "$file: $!";
  my ($section, @names);
  while (my $line = <$pod>) {
    $section = $1 if $line =~ /\A=head1 (.+)/;
    next if ($section // '') !~ $sections;
    push @names, split /,\s*/, $1 if $line =~ /\A=head2 (.+?)\s*\z/;
  }
  return grep {/\A[a-z][a-z0-9_]*\z/} @names;    # not "Options" etc.
}

# The subs of $class, not those it imported or generated for attributes,
# nor the keyword `has` of Sentry::Internal::Base, nor those it documents
# as for tests (not for applications)
sub defined_subs ($class) {
  no strict 'refs';
  my %excluded = map { ($_ => 1) } Sentry::Internal::Base::attributes($class),
    documented($class, qr/\AFOR TESTS\z/);
  return grep {
         !/\A_/
      && $_ ne 'has'
      && !$excluded{$_}
      && defined &{"${class}::$_"}
      && B::svref_2object(\&{"${class}::$_"})->GV->STASH->NAME eq $class
  } keys %{"${class}::"};
}

sub public_methods ($class) {
  my %names = map { ($_ => 1) } documented($class), defined_subs($class);
  return [sort keys %names];
}

# Objects as their class, for comparing what they returned
sub shape ($value) {
  return ref $value if blessed $value || ref $value eq 'CODE';
  return [map { shape($_) } $value->@*] if ref $value eq 'ARRAY';
  return { map { ($_ => shape($value->{$_})) } keys $value->%* }
    if ref $value eq 'HASH';
  return $value;
}

my $sdk   = 'Sentry::SDK';
my $scope = sub { Sentry::Scope->get_current_scope };
my $ok    = sub {'result'};

# Not recording: nothing is sent when it ends
my $span_of = sub ($start) {
  my $span  = $start->({ name => 'work' });
  my @ended = $span->end;
  return [ref $span, !$span->is_recording, @ended];
};
my $unsampled = ['Sentry::Tracing::NoopSpan', !!1];

# Per class and method: how it is called and what it returns, in list
# context, objects replaced by their class (see shape)
my %API = (
  'Sentry::SDK' => {
    init       => [sub { $sdk->init({ dsn => '' }) }, []],
    get_client =>
      [sub { (ref $sdk->get_client, !$sdk->get_client->is_active) }, \'client'],
    get_global_scope    => [sub { $sdk->get_global_scope }, ['Sentry::Scope']],
    get_isolation_scope =>
      [sub { $sdk->get_isolation_scope }, ['Sentry::Scope']],
    get_current_scope => [sub { $sdk->get_current_scope }, ['Sentry::Scope']],
    with_scope        => [sub { $sdk->with_scope($ok) },   ['result']],
    with_isolation_scope =>
      [sub { $sdk->with_isolation_scope($ok) }, ['result']],
    capture_message   => [sub { $sdk->capture_message('m') },   [undef]],
    capture_exception => [sub { $sdk->capture_exception('e') }, [undef]],
    capture_event     =>
      [sub { $sdk->capture_event({ message => 'm' }) }, [undef]],
    capture_feedback =>
      [sub { $sdk->capture_feedback({ message => 'm' }) }, [undef]],
    logger           => [sub { $sdk->logger },        ['Sentry::Logs']],
    metrics          => [sub { $sdk->metrics },       ['Sentry::Metrics']],
    last_event_id    => [sub { $sdk->last_event_id }, [undef]],
    configure_scope  => [sub { $sdk->configure_scope($ok) },               []],
    add_breadcrumb   => [sub { $sdk->add_breadcrumb({ message => 'm' }) }, []],
    add_feature_flag => [sub { $sdk->add_feature_flag(flag => !!1) },      []],
    set_tag          => [sub { $sdk->set_tag(a => 1) },                    []],
    set_tags         => [sub { $sdk->set_tags({ a => 1 }) },               []],
    set_extra        => [sub { $sdk->set_extra(a => 1) },                  []],
    set_extras       => [sub { $sdk->set_extras({ a => 1 }) },             []],
    set_attributes   => [sub { $sdk->set_attributes({ a => 1 }) },         []],
    set_context      => [sub { $sdk->set_context(a => { b => 1 }) },       []],
    set_user         => [sub { $sdk->set_user({ id => 1 }) },              []],
    set_level => [sub { $sdk->set_level(Sentry::Severity::WARNING) }, []],
    set_transaction_name  => [sub { $sdk->set_transaction_name('work') }, []],
    http_transaction_name =>
      [sub { $sdk->http_transaction_name(GET => '/a') }, ['GET /a']],
    get_current_span       => [sub { $sdk->get_current_span },       [undef]],
    ignore_current_request => [sub { $sdk->ignore_current_request }, []],
    start_span             => [
      sub {
        $span_of->(sub ($options) {
          $sdk->start_span($options);
        });
      },
      [$unsampled]
    ],
    new_trace        => [sub { $sdk->new_trace($ok) },          ['result']],
    continue_trace   => [sub { $sdk->continue_trace({}, $ok) }, ['result']],
    get_traceparent  => [sub { $sdk->get_traceparent },         [undef]],
    get_baggage      => [sub { $sdk->get_baggage },             [undef]],
    capture_check_in => [
      sub {
        $sdk->capture_check_in({ monitor_slug => 'job', status => 'ok' });
      },
      [undef]
    ],
    monitor       => [sub { $sdk->monitor(job => $ok) }, ['result']],
    start_session => [sub { $sdk->start_session },       []],
    end_session   => [sub { $sdk->end_session },         []],
    flush         => [sub { $sdk->flush },               [!!1]],
    close         => [sub { $sdk->close },               [!!1]],
  },
  'Sentry::Scope' => {
    get_global_scope =>
      [sub { Sentry::Scope->get_global_scope }, ['Sentry::Scope']],
    get_isolation_scope =>
      [sub { Sentry::Scope->get_isolation_scope }, ['Sentry::Scope']],
    get_current_scope =>
      [sub { Sentry::Scope->get_current_scope }, ['Sentry::Scope']],
    get_client => [
      sub {
        (ref Sentry::Scope->get_client,
          !Sentry::Scope->get_client->is_active);
      },
      \'client'
    ],
    get_active_span => [sub { Sentry::Scope->get_active_span }, [undef]],
    with_scope      => [sub { Sentry::Scope->with_scope($ok) }, ['result']],
    with_isolation_scope =>
      [sub { Sentry::Scope->with_isolation_scope($ok) }, ['result']],
    use_scopes => [
      sub { Sentry::Scope->use_scopes(Sentry::Scope->new, $scope->(), $ok) },
      ['result']
    ],
    bind_scopes => [sub { Sentry::Scope->bind_scopes($ok)->() }, ['result']],
    trace_id    =>
      [sub { Sentry::Scope->trace_id =~ /\A[0-9a-f]{32}\z/ }, [!!1]],
    trace_propagation => [
      sub {
        my ($sentry_trace, $sampling_context)
          = Sentry::Scope->trace_propagation;
        return ($sentry_trace =~ /\A[0-9a-f]{32}-[0-9a-f]{16}\z/,
          defined $sampling_context->{trace_id});
      },
      [!!1, !!1]
    ],
    (
      map {
        my ($method, @args) = $_->@*;
        ($method => [sub { $scope->()->$method(@args) }, ['Sentry::Scope']])
      } (
        [set_tag              => a => 1],
        [set_tags             => { a => 1 }],
        [set_extra            => a => 1],
        [set_extras           => { a => 1 }],
        [set_attribute        => a => 1],
        [set_attributes       => { a => 1 }],
        [remove_attribute     => 'a'],
        [set_context          => a => { b => 1 }],
        [set_user             => { id => 1 }],
        [set_level            => Sentry::Severity::WARNING],
        [set_fingerprint      => ['{{ default }}']],
        [set_span             => undef],
        [set_client           => undef],
        [set_transaction_name => 'work'],
        [add_breadcrumb       => { message => 'm' }],
        [add_breadcrumb_by    => Sentry::Client::NoOp->new, { message => 'm' }],
        [
          adopt_transaction_name => work =>
            Sentry::Internal::TransactionSource::TASK
        ],
        [forget_last_event_id => ()],
        [set_session          => undef],
        [
          set_propagation_context =>
            Sentry::Internal::Tracing::PropagationContext->new
        ],
        [add_feature_flag            => flag => !!1],
        [clear_feature_flags         => ()],
        [clear_breadcrumbs           => ()],
        [clear                       => ()],
        [add_event_processor         => $ok],
        [add_error_processor         => $ok],
        [set_new_propagation_context => ()],
        [continue_trace              => {}],
        [clone                       => ()],
        [add_attachment              => { bytes => 'x', filename => 'a.txt' }],
        [clear_attachments           => ()],
        [update                      => { tags => { a => 1 } }],
      )
    ),
    session_cookie   => [sub { $scope->()->session_cookie },   []],
    breadcrumbs      => [sub { $scope->()->breadcrumbs },      [[]]],
    request          => [sub { $scope->()->request },          [undef]],
    session          => [sub { $scope->()->session },          [undef]],
    integration_data => [sub { $scope->()->integration_data }, [{}]],
    trace_state      => [
      sub { $scope->()->trace_state },
      ['Sentry::Internal::Scope::TraceState']
    ],
    unit_of_work => [
      sub { $scope->()->unit_of_work },
      ['Sentry::Internal::Scope::UnitOfWork']
    ],
    start_unit_of_work =>
      [sub { $scope->()->start_unit_of_work }, ['Sentry::Scope']],
    get_span            => [sub { $scope->()->get_span }, [undef]],
    propagation_context => [
      sub { $scope->()->propagation_context },
      ['Sentry::Internal::Tracing::PropagationContext']
    ],
    trace_ids => [
      sub {
        my ($trace_id, $span_id) = $scope->()->trace_ids;
        return ($trace_id =~ /\A[0-9a-f]{32}\z/, $span_id);
      },
      [!!1, undef]
    ],
    capture_message   => [sub { $scope->()->capture_message('m') }, [undef]],
    capture_exception =>
      [sub { $scope->()->capture_exception('e') }, [undef]],
    capture_event =>
      [sub { $scope->()->capture_event({ message => 'm' }) }, [undef]],
    capture_event_by => [
      sub {
        $scope->()
          ->capture_event_by(Sentry::Client::NoOp->new, { message => 'm' });
      },
      [undef]
    ],
    capture_feedback =>
      [sub { $scope->()->capture_feedback({ message => 'm' }) }, [undef]],
    capture_log =>
      [sub { $scope->()->capture_log({ level => 'info', body => 'm' }) }, []],
    capture_span => [
      sub {
        $scope->()
          ->capture_span(
            Sentry::Tracing::Span->new(name => 'work', end_timestamp => 1));
      },
      []
    ],
    capture_metric => [
      sub {
        $scope->()
          ->capture_metric({ type => 'counter', name => 'jobs', value => 1 });
      },
      []
    ],
    start_span => [
      sub {
        $span_of->(sub ($options) {
          $scope->()->start_span($options);
        });
      },
      [$unsampled]
    ],
    dynamic_sampling_context_of => [
      sub {
        my $trace_id
          = $scope->()->apply_to_event({})->{contexts}{trace}{trace_id};

        # Deprecated: its warning is t/scope.t's
        my @result;
        stderr_of {
          @result = (
            defined $scope->()->dynamic_sampling_context_of($trace_id)
              ->{trace_id},
            $scope->()->dynamic_sampling_context_of('other')
          );
        };
        return @result;
      },
      [!!1, undef]
    ],
    apply_to_event => [
      sub { [sort keys $scope->()->apply_to_event({})->%*] },
      [[qw(breadcrumbs contexts extra tags)]]
    ],
    add_global_event_processor => [
      sub {
        Sentry::Scope::add_global_event_processor($ok);
        return pop Sentry::Scope::get_global_event_processors()->@*;
      },
      ['CODE']
    ],
    get_global_event_processors =>
      [sub { Sentry::Scope::get_global_event_processors() }, [[]]],
  },
  'Sentry::Logs' => {
    map {
      my $level = $_;
      ($level => [sub { $sdk->logger->$level('m %s', [1]) }, []])
    } qw(trace debug info warn error fatal)
  },
  'Sentry::Metrics' => {
    count        => [sub { $sdk->metrics->count('jobs') },             []],
    gauge        => [sub { $sdk->metrics->gauge(queue => 3) },         []],
    distribution => [sub { $sdk->metrics->distribution(took => 0.5) }, []],
  },
);

# What get_client returns (\'client' above): an inactive client, NoOp
# unless closed
my %CLIENT = (
  'not initialized' => ['Sentry::Client::NoOp', !!1],
  'without DSN'     => ['Sentry::Client::NoOp', !!1],
  'closed'          => ['Sentry::Client',       !!1],
);

# Each returns the cores that could have sent anything: the closed one's
my %STATE = (
  'not initialized' => sub { () },
  'without DSN'     => sub { Sentry::SDK->init({ dsn => '' }); () },
  'closed'          => sub {
    Sentry::SDK->init({
      transport => Sentry::Transport::Memory->new,
      release   => '1.0',                            # sessions
    });
    my $client = Sentry::SDK->get_client;
    Sentry::SDK->close;
    my $core = Sentry::Internal::Client::Cores->of($client);
    $core->transport->clear;    # the session close sent
    return $core;
  },
);

# Also what waits in the buffers (logs, metrics, client reports)
sub sent_by (@cores) {
  return [map { $_->scheduler->send_all; $_->transport->envelopes->@* } @cores];
}

# Where the SDK is off, its parts do nothing: the client before init and
# without DSN has the public methods of Sentry::Client, its core those of
# the core of Sentry::Client
describe 'The NoOp variant' => sub {
  my %variant_of = (
    'Sentry::Client'                 => 'Sentry::Client::NoOp',
    'Sentry::Internal::Client::Core' =>
      'Sentry::Internal::Client::Core::NoOp',
  );
  for my $class (sort keys %variant_of) {
    my $noop = $variant_of{$class};
    # Also those it inherits of Sentry::Internal::Client::NoOp
    it "of $class has its methods" => sub {
      my %methods
        = map { ($_ => 1) }
        map   { public_methods($_)->@* }
        grep  {/::NoOp\z/} mro::get_linear_isa($noop)->@*;
      is_deeply [sort keys %methods],
        [grep { $_ ne 'new' } public_methods($class)->@*];
    };
  }
};

describe 'The public API' => sub {
  for my $class (sort keys %API) {
    it "of $class is listed here completely" => sub {
      is_deeply [sort keys $API{$class}->%*], public_methods($class);
    };
  }

  for my $state (sort keys %STATE) {
    describe $state => sub {
      my @cores;
      before each => sub {
        fresh_scopes();
        @cores = $STATE{$state}->();
      };

      for my $class (sort keys %API) {
        for my $method (sort keys $API{$class}->%*) {
          my ($call, $expected) = $API{$class}{$method}->@*;
          $expected = $CLIENT{$state} if ref $expected eq 'SCALAR';

          it "$class->$method returns its empty value, quietly" => sub {
            my @result;
            my $stderr = stderr_of {
              @result = eval { shape([$call->()]) } // "died: $@";
            };

            is_deeply [@result, $stderr, sent_by(@cores)],
              [$expected, '', []];
          };
        }
      }
    };
  }
};

runtests;
