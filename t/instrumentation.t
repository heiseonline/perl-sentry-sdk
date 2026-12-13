use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Errno                        ();
use File::Spec                   ();
use Fixture::Instrumentation     ();
use Fixture::AtGlobalDestruction qw(output_at_global_destruction);
use Local::Capture               qw(debug_log_of stderr_of);
use Local::Recorded              qw(attributes_of sent_spans start_root_span);
use Local::Scopes                qw(fresh_scopes);
use Sentry::Client               ();
use Sentry::Instrumentation      ();
use Sentry::Instrumentation::Db  ();
use Sentry::Instrumentation::Patcher               ();
use Sentry::Instrumentation::Web::Request          ();
use Sentry::Instrumentation::Web::RequestData::Env ();
use Sentry::Internal::Integration                  ();
use Sentry::Integration::Base                      ();
use Sentry::Scope                                  ();
use Sentry::SDK                                    ();
use Sentry::Test                                   ();
use Sentry::Tracing::Span                          ();
use Sentry::Transport::Memory                      ();
use Sentry::Internal::Process                      ();

{

  # Croaks at its caller, like most CPAN modules
  package My::Remote;
  use Sentry::Internal::Base -base;
  use Carp qw(croak);
  $INC{'My/Remote.pm'} = __FILE__;

  sub fetch ($self) { croak 'no answer' }

  # Records its calls in a span, as the SDK's integrations do
  package My::RemoteIntegration;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install ($self) {
    $self->patch(
      'My::Remote',
      'My::Remote',
      'fetch',
      {
        before => sub ($integration, $context, @) {
          return $integration->instrumentation($context)
            ->start_span({ op => 'remote' });
        },
        finally => sub ($integration, $context, $span, $outcome) {
          $integration->instrumentation($context)->end_span($span, $outcome);
        },
      }
    );
  }
}

my $credentials = 'https://jane:hunter2@example.com/?token=abc';
my $scrubbed    = 'https://example.com/?token=[Filtered]';

# Callbacks of the application's objects (e.g. a MongoDB client's DEMOLISH)
# still run then: the SDK's state they would work with may be gone
describe 'guarded() in global destruction' => sub {
  it 'runs nothing' => sub {
    is output_at_global_destruction(
      q{Sentry::Instrumentation::guarded(sub { print "ran\n" })}), '';
  };
};

describe 'guarded_callback()' => sub {
  # E.g. a server checking $! after it closed the body, which sends
  it "leaves \$!, \$? and \$@ to its caller, as the code saw them" => sub {
    ($!, $?, $@) = (Errno::ENOENT(), 256, "around\n");
    my @seen;
    my $result = Sentry::Instrumentation::guarded_callback(sub {
      @seen = (0+ $!, $?, $@);
      ($!, $?, $@) = (Errno::EAGAIN(), 512, "inside\n");
      return 'done';
    });

    is_deeply [$result, \@seen, [0+ $!, $?, $@]],
      [
        'done',
        [Errno::ENOENT(), 256, "around\n"],
        [Errno::ENOENT(), 256, "around\n"]
      ];
  };

  it 'leaves them also when the code dies' => sub {
    my @after;
    stderr_of {
      ($!, $?) = (Errno::ENOENT(), 256);
      Sentry::Instrumentation::guarded_callback(
        sub { ($!, $?) = (1, 1); die "x\n" });
      @after = (0+ $!, $?);
    };

    is_deeply \@after, [Errno::ENOENT(), 256];
  };
};

describe 'in_span()' => sub {
  it "keeps the code's \$! and \$?, whatever the SDK does afterwards" => sub {
    my $instrumentation = Sentry::Instrumentation->new;
    my @status          = do {
      $instrumentation->in_span(
        { op => 'test' },
        sub ($) { ($!, $?) = (Errno::ENOENT(), 256) },
        sub (@) { ($!, $?) = (0, 0) }
      );
      (0+ $!, $?);
    };

    is_deeply \@status, [Errno::ENOENT(), 256];
  };

  context 'with code that dies inside nested spans' => sub {
    my ($parent, @handled, @statuses, $error);

    before each => sub {
      fresh_scopes(Sentry::Client->new(
        options => {
          traces_sample_rate => 1,
          transport          => Sentry::Transport::Memory->new,
        }
      ));
      $parent = start_root_span();
      (@handled, @statuses) = ();

      my $instrumentation = Sentry::Instrumentation->new;
      local $SIG{__DIE__} = sub ($message) { push @handled, $message };
      my $nested = sub ($op, $code) {
        $instrumentation->in_active_span({ op => $op },
          $code, sub ($span, $error, @) { push @statuses, [$op, $error] });
      };
      $error = eval {
        $nested->(
          outer => sub ($) {
            $nested->(inner => sub ($) { die "failed\n" });
          }
        );
        1;
      } ? undef : $@;
    };

    it "runs the application's die handler once" => sub {
      is_deeply [\@handled, $error], [["failed\n"], "failed\n"];
    };

    it 'ends every span as failed, innermost first' => sub {
      is_deeply [
        \@statuses,
        [
          map { [$_->{name}, $_->{status}, $_->{parent_span_id}] }
            sent_spans()->@*
        ]
        ],
        [
          [[inner => "failed\n"], [outer => "failed\n"]],
          [
            ['inner', 'error', sent_spans()->[1]{span_id}],
            ['outer', 'error', "@{[ $parent->span_id ]}"]
          ]
        ];
    };
  };

  it "leaves \$@ to the caller's code, as without the SDK" => sub {
    my $instrumentation = Sentry::Instrumentation->new;
    my @seen;
    $@ = "earlier\n";
    $instrumentation->in_span({ op => 'test' }, sub ($) { push @seen, $@ });
    push @seen, $@;
    $instrumentation->in_span(
      { op => 'test' },
      sub ($) {
        eval { die "inner\n" }
      }
    );
    push @seen, $@;

    is_deeply \@seen, ["earlier\n", "earlier\n", "inner\n"];
  };

  it 'keeps the calling context' => sub {
    my $instrumentation = Sentry::Instrumentation->new;
    my @contexts;
    my $code   = sub ($) { push @contexts, wantarray; return (1, 2) };
    my @list   = $instrumentation->in_span({ op => 'test' }, $code);
    my $scalar = $instrumentation->in_span({ op => 'test' }, $code);
    $instrumentation->in_span({ op => 'test' }, $code);

    is_deeply [\@contexts, \@list, $scalar], [[!!1, !!0, undef], [1, 2], 2];
  };
};

describe 'in_active_span()' => sub {
  my $parent;

  before each => sub {
    fresh_scopes(Sentry::Client->new);
    $parent = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($parent);
  };

  it 'makes its span the active one while the code runs' => sub {
    my $instrumentation = Sentry::Instrumentation->new;
    my $finished;
    my ($span, $active) = $instrumentation->in_active_span(
      { op => 'outer' },
      sub ($span) { ($span, Sentry::Scope->get_active_span) },
      sub ($span, $error, @result) { $finished = [$error, @result] },
    );

    is_deeply [
      $active == $span,                          $span->parent_span_id,
      Sentry::Scope->get_active_span == $parent, $finished,
      ],
      [!!1, $parent->span_id, !!1, [undef, $span, $active]];
  };

  it 'calls the code and on_finish without a span when not tracing' => sub {
    my $instrumentation = Sentry::Instrumentation->new(tracing => 0);
    my @calls;
    my $result = $instrumentation->in_active_span(
      { op => 'outer' },
      sub ($span) { push @calls, [$span, Sentry::Scope->get_active_span]; 7 },
      sub ($span, $error, @result) { push @calls, [$span, $error, @result] },
    );

    is_deeply [$result, @calls], [7, [undef, $parent], [undef, undef, 7]];
  };
};

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing:
# what integrations collect is scrubbed when they collect it; what the
# application sets is sent as it set it (t/user-set-data.t)
describe 'Data an integration collects' => sub {
  my $sentry;

  before each => sub {
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      traces_sample_rate   => 1,
    });
    $sentry = Sentry::Test->start;
  };

  after each => sub { Sentry::Test->stop };

  it 'is scrubbed in breadcrumbs' => sub {
    Sentry::Instrumentation->new->add_breadcrumb({
      category => 'remote',
      message  => "Fetched $credentials",
      data     => { password => 'hunter2', url => $credentials },
    });

    is_deeply [map { +{ %$_{qw(category message data)} } }
        Sentry::Scope->get_isolation_scope->breadcrumbs->@*],
      [{
        category => 'remote',
        message  => "Fetched $scrubbed",
        data     => { password => '[Filtered]', url => $scrubbed },
      }];
  };

  it 'is not added while the client is not active' => sub {
    my $before = Sentry::Scope->get_isolation_scope->breadcrumbs;
    Sentry::SDK->close;
    Sentry::Instrumentation->new->add_breadcrumb(
      { category => 'remote', message => 'Fetched' });

    is_deeply(Sentry::Scope->get_isolation_scope->breadcrumbs, $before);
  };

  # Its name may be any, only the framework knows it
  it 'has the session cookie of the request being served filtered' => sub {
    Sentry::Scope->get_isolation_scope->start_unit_of_work(
      request => Sentry::Instrumentation::Web::Request->new(
        data => Sentry::Instrumentation::Web::RequestData::Env->new(
          session_cookie => 'my_app'
        )
      )
    );
    Sentry::Instrumentation->new->add_breadcrumb(
      { category => 'remote', data => { my_app => 'abc', lang => 'de' } });

    is_deeply(Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{data},
      { my_app => '[Filtered]', lang => 'de' });
  };

  it 'is scrubbed in the attributes of spans' => sub {
    my $instrumentation = Sentry::Instrumentation->new(origin => 'auto.test');
    my $root            = start_root_span();
    $instrumentation->in_span(
      {
        op   => 'remote',
        data => { password => 'hunter2', 'url.full' => $credentials }
      },
      sub ($span) {
        $instrumentation->set_attributes($span, { api_key => 'abc', n => 1 });
      }
    );
    $root->end;

    is_deeply attributes_of(sent_spans()->[0]),
      {
        password   => '[Filtered]',
        'url.full' => $scrubbed,
        api_key    => '[Filtered]',
        n          => 1,
      };
  };
};

# Normalized when an integration records them and again when the span is
# sent: what the first cut must stay as it was
describe 'Attributes of spans cut to normalize_max_breadth' => sub {
  before each => sub {
    Sentry::SDK->init({
      dsn                   => 'https://key@example.com/1',
      default_integrations  => 0,
      traces_sample_rate    => 1,
      normalize_max_breadth => 2,
    });
    Sentry::Test->start;
  };

  after each => sub { Sentry::Test->stop };

  it 'keep the first keys' => sub {
    my $instrumentation = Sentry::Instrumentation->new(origin => 'auto.test');
    my $root            = start_root_span();
    $instrumentation->in_span(
      { op => 'remote' },
      sub ($span) {
        $instrumentation->set_attributes($span,
          { headers => { a => 1, b => 2, c => 3 } });
      }
    );
    $root->end;

    is_deeply attributes_of(sent_spans()->[0]),
      { headers => '{"...":"[MaxProperties ~]","a":1,"b":2}' };
  };
};

# https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization-in-the-sdk:
# the SDK must not scrub a parameterized form
describe 'Parameterized forms an integration collects' => sub {
  # A name a credential rule matches
  my $text = 'SELECT "Basic dXNlcjpwYXNz" FROM t';

  before each => sub {
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      traces_sample_rate   => 1,
    });
    Sentry::Test->start;
  };

  after each => sub { Sentry::Test->stop };

  it 'are not scrubbed in the attributes of spans' => sub {
    my $instrumentation = Sentry::Instrumentation->new(origin => 'auto.test');
    my $root            = start_root_span();
    $instrumentation->in_span(
      {
        op            => 'db',
        data          => { 'db.system.name' => $text },
        parameterized => { 'db.query.text'  => $text },
      },
      sub ($span) { }
    );
    $root->end;

    is_deeply attributes_of(sent_spans()->[0]),
      {
        'db.system.name' => 'SELECT "Basic [Filtered]" FROM t',
        'db.query.text'  => $text,
        'sentry.domain'  => ',t,',
      };
  };

  it 'are not scrubbed in breadcrumbs' => sub {
    Sentry::Instrumentation->new->add_breadcrumb({
      category      => 'query',
      message       => "Fetched $credentials",
      data          => { password => 'hunter2' },
      parameterized =>
        { message => $text, data => { 'db.query.text' => $text } },
    });

    my $added = Sentry::Scope->get_isolation_scope->breadcrumbs->[-1];
    is_deeply { %$added{qw(category message data)} },
      {
        category => 'query',
        message  => $text,
        data     => { password => '[Filtered]', 'db.query.text' => $text },
      };
  };
};

describe 'parent_span()' => sub {
  my $sentry;

  after each => sub { Sentry::Test->stop };

  it 'counts the span an instrumented call without parent did not get' =>
    sub {
      $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
      fresh_scopes(Sentry::SDK->get_client);
      my $instrumentation = Sentry::Instrumentation->new;
      $instrumentation->in_span({ op => 'remote' }, sub ($) {1});
      my $parent = $instrumentation->parent_span;

      is_deeply [$parent, $sentry->discarded_events],
      [
        undef,
        [{ reason => 'no_parent_span', category => 'span', quantity => 2 }]
      ];
    };

  it 'logs where a call without parent came from, once per op and origin' =>
    sub {
      Sentry::Test->start({ traces_sample_rate => 1 });
      fresh_scopes(Sentry::SDK->get_client);
      my $instrumentation
      = Sentry::Instrumentation->new(origin => 'auto.test.orphans');
      my $log = debug_log_of {
        for my $span_context (
          { op => 'orphan.a' },
          { op => 'orphan.a' },
          { op => 'orphan.b' },
          { op => 'orphan.a', origin => 'auto.test.b' }
        ) {
          Fixture::Instrumentation::in_span($instrumentation, $span_context);
        }
      };

      my $place = sub ($op, $origin) {
        "[Sentry::Instrumentation] No parent span for op $op (origin $origin)"
        . ' at '
        . File::Spec->abs2rel($INC{'Fixture/Instrumentation.pm'})
        . ' line 8'
        . ' in Fixture::Instrumentation::in_span:'
        . ' its spans are dropped; start a root span around such work';
      };
      is_deeply [grep {/No parent span/} split /\n/, $log],
      [
        $place->('orphan.a', 'auto.test.orphans'),
        $place->('orphan.b', 'auto.test.orphans'),
        $place->('orphan.a', 'auto.test.b'),
      ];
    };

  it 'counts nothing if there would be no span anyway' => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => undef });
    Sentry::Instrumentation->new->in_span({ op => 'remote' }, sub ($) {1});
    Sentry::Test->start({ traces_sample_rate => 1 });
    Sentry::Instrumentation->new(tracing => 0)
      ->in_span({ op => 'remote' }, sub ($) {1});

    is_deeply $sentry->discarded_events, [];
  };
};

describe 'parent_span() of several spans' => sub {
  after each => sub { Sentry::Test->stop };

  it 'counts each of them' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    fresh_scopes(Sentry::SDK->get_client);
    Sentry::Instrumentation->new->parent_span(3);

    is_deeply $sentry->discarded_events,
      [{ reason => 'no_parent_span', category => 'span', quantity => 3 }];
  };
};

describe 'Sentry::Instrumentation::Db->span_data()' => sub {
  it 'names what integrations know as Sentry\'s conventions do' => sub {
    is_deeply(
      Sentry::Instrumentation::Db->span_data(
        system     => 'postgresql',
        driver     => 'DBD::Pg',
        namespace  => 0,
        collection => 'users',
        operation  => 'SELECT',
        user       => 'app',
        address    => 'db.example.com',
        port       => '5432',
      ),
      {
        'db.system.name'     => 'postgresql',
        'db.driver.name'     => 'DBD::Pg',
        'db.namespace'       => '0',
        'db.collection.name' => 'users',
        'db.operation.name'  => 'SELECT',
        'db.user'            => 'app',
        'server.address'     => 'db.example.com',
        'server.port'        => 5432,
      }
    );
  };

  it 'leaves out what is unknown, empty, a reference or no port' => sub {
    is_deeply(
      Sentry::Instrumentation::Db->span_data(
        system     => 'redis',
        namespace  => undef,
        collection => '',
        operation  => ['GET'],
        port       => '/tmp/redis.sock',
      ),
      { 'db.system.name' => 'redis' }
    );
  };

  it 'dies on names it does not know' => sub {
    like dies { Sentry::Instrumentation::Db->span_data(table => 'users') },
      qr/\AUnknown span data: table /;
  };
};

describe 'Sentry::Instrumentation::Db->query_parameters()' => sub {
  it 'keeps references for the normalizer, stringifies the rest' => sub {
    my $list = [1, 2];
    is_deeply(
      Sentry::Instrumentation::Db->new->query_parameters([42, undef, $list]),
      { 'db.query.parameter.0' => '42', 'db.query.parameter.2' => $list }
    );
  };
};

# https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/#query-parameterization
describe 'Sentry::Instrumentation::Db->span_name()' => sub {
  my $db   = Sentry::Instrumentation::Db->new;
  my %data = (
    'db.query.summary'         => 'SELECT users',
    'db.operation.name'        => 'find',
    'db.collection.name'       => 'users',
    'db.stored_procedure.name' => 'import',
    'db.namespace'             => 'shop',
    'server.address'           => 'db.example.com',
    'db.system.name'           => 'mongodb',
  );
  my sub without (@keys) {
    my %rest = %data;
    delete @rest{@keys};
    return \%rest;
  }

  it 'is the parameterized query, else the first the spec lists' => sub {
    is_deeply [
      $db->span_name(\%data, 'SELECT * FROM users WHERE id = ?'),
      $db->span_name(\%data),
      $db->span_name(without('db.query.summary'), ''),
      $db->span_name(without(qw(db.query.summary db.operation.name))),
      $db->span_name(
        without(
          qw(db.query.summary db.collection.name db.stored_procedure.name))
      ),
      $db->span_name(
        without(qw(db.query.summary db.collection.name
          db.stored_procedure.name db.namespace))
      ),
      $db->span_name({
        'db.operation.name' => 'find', 'db.system.name' => 'mongodb', }),
      ],
      [
        'SELECT * FROM users WHERE id = ?',
        'SELECT users',
        'find users',
        'users',
        'find shop',
        'find db.example.com',
        'mongodb',
      ];
  };
};

describe 'Sentry::Instrumentation::Db->query_text()' => sub {
  it 'is the query as it is only with send_default_pii, else parameterized' =>
    sub {
      my $text = sub ($pii) {
        fresh_scopes(
          Sentry::Client->new(options => { send_default_pii => $pii }));
        return [
          Sentry::Instrumentation::Db->new->query_text(
            'SELECT * FROM users WHERE id = ?',
            sub {'SELECT * FROM users WHERE id = 17'}
          )
        ];
      };
      is_deeply [$text->(0), $text->(1)],
      [
        ['SELECT * FROM users WHERE id = ?',  !!1],
        ['SELECT * FROM users WHERE id = 17', !!0],
      ];
    };
};

describe 'A call in a span of an integration' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    Sentry::Test->start({
      traces_sample_rate => 1,
      integrations       => [My::RemoteIntegration->new],
    });
  };

  after each => sub { Sentry::Test->stop };

  it "croaks at the application's line, as without the SDK" => sub {
    my $root = start_root_span();
    my $error
      = eval { Fixture::Instrumentation::fetch(My::Remote->new); 1 }
      ? undef
      : $@;
    $root->end;

    is $error, "no answer at $INC{'Fixture/Instrumentation.pm'} line 12.\n";
  };
};

describe 'in_active_span()' => sub {
  before each => sub { fresh_scopes(Sentry::Client->new) };

  it 'keeps what the code sets on the current scope to its span' => sub {
    Sentry::Scope->get_current_scope->set_span(Sentry::Tracing::Span->new);
    Sentry::Instrumentation->new->in_active_span({ op => 'outer' },
      sub ($) { Sentry::Scope->get_current_scope->set_tag(inner => 1) });

    is_deeply(Sentry::Scope->get_current_scope->tags // {}, {});
  };
};

runtests;
