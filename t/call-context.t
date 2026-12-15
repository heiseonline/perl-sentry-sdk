use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Scopes qw(fresh_scopes);
use Scalar::Util qw(refaddr weaken);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Instrumentation;
use Sentry::Instrumentation::HttpClient;
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;
use Sentry::Integration::Base;
use Sentry::Internal::CallContext;
use Sentry::Internal::CallContext::Epoch ();
use Sentry::Internal::Process ();
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Transport::Memory;

# What a call of the SDK works with is resolved once where it enters and
# passed inward. Init and set_client may change the client meanwhile:
# what spans phases (a request) resolves it again then.

{
  package My::Store;
  $INC{'My/Store.pm'} = __FILE__;

  sub fetch($class, $key) {
    return "value of $key";
  }

  # Names the key only where the client making the call may send it
  package My::StoreIntegration;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install($self) {
    $self->patch('My::Store', 'My::Store', 'fetch', {
      before => sub ($integration, $context, $class, $key) {
        $integration->instrumentation($context)->add_breadcrumb({
          category => 'store',
          message => $context->options->send_default_pii ? $key : 'a key',
        });
        return;
      },
    });
  }
}

sub new_client(%options) {
  my $client = Sentry::Client->new(options => {
    transport => Sentry::Transport::Memory->new,
    default_integrations => 0,
    %options,
  });
  Sentry::Internal::Client::Cores->of($client)->setup_integrations;
  return $client;
}

sub messages($client) {
  return [
    map { $_->{message} } Sentry::Internal::Client::Cores->of(
      $client,
    )->transport->events->@*,
  ];
}

sub breadcrumbs_sent($client) {
  return [
    map {
      [map { $_->{message} } $_->{breadcrumbs}{values}->@*]
    } Sentry::Internal::Client::Cores->of($client)->transport->events->@*,
  ];
}

sub in_request($cb) {
  return Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
    my $request = Sentry::Instrumentation::Web::Request->begin(
      data => Sentry::Instrumentation::Web::RequestData::Env->new(
        environment => { REQUEST_METHOD => 'GET', REQUEST_URI => '/' },
      ),
      name => 'GET /',
    );
    $cb->();
    $request->finish(200)->release;
  });
}

describe 'A call context' => sub {
  my ($client, $other);
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $client = fresh_scopes(new_client());
    $other = new_client();
  };

  it 'is the client in effect with its options' => sub {
    my $context = Sentry::Internal::CallContext->current;

    is_deeply [map { refaddr $_ } $context->client, $context->options],
      [map { refaddr $_ } $client, $client->get_options];
  };

  it 'is made once per client' => sub {
    my @contexts = map { Sentry::Internal::CallContext->current } 1, 2;
    Sentry::Scope->get_global_scope->set_client($other);
    push @contexts, Sentry::Internal::CallContext->current;

    is_deeply
      [(map { refaddr $_ } @contexts), (map { refaddr $_->client } @contexts)],
      [
        (map { refaddr $_ } @contexts[0, 0, 2]),
        (map { refaddr $_ } $client, $client, $other),
      ];
  };

  # Looked up again only once the scopes in effect or the epoch changed
  it 'is that of the client of the scopes in effect' => sub {
    my $client_of = sub {
      refaddr(Sentry::Internal::CallContext->current->client);
    };
    my @clients = $client_of->();
    Sentry::SDK->with_isolation_scope(sub ($isolation) {
      push @clients, $client_of->();
      $isolation->set_client($other);
      push @clients, $client_of->();
      Sentry::SDK->with_scope(sub ($) { push @clients, $client_of->() });
    });
    push @clients, $client_of->();

    # Scopes made with a client, which advances no epoch
    for my $with ($client, $other, $client, $other) {
      my $scopes = Sentry::Scope::Context->new(
        isolation => Sentry::Scope->new(client => $with),
        current => Sentry::Scope->new,
      );
      push @clients, Sentry::Scope::Context->run($scopes, $client_of);
    }

    is_deeply \@clients, [
      map { refaddr $_ }
        ($client) x 2,
        ($other) x 2,
        $client,
        ($client, $other) x 2,
    ];
  };

  it 'binds an instrumentation once' => sub {
    my $context = Sentry::Internal::CallContext->current;
    my $configured = Sentry::Instrumentation->new;
    my @bound = map { $context->instrumentation($configured) } 1, 2;

    is_deeply [map { refaddr $_ } @bound, $bound[0]->context],
      [refaddr $bound[0], refaddr $bound[0], refaddr $context];
  };

  it 'records nothing once its client is gone' => sub {
    my $gone = new_client();
    my $context = Sentry::SDK->with_isolation_scope(sub ($isolation) {
      $isolation->set_client($gone);
      return Sentry::Internal::CallContext->current;
    });
    undef $gone;

    is_deeply
      [
        $context->client->is_active,
        $context->core->is_active,
        $context->integration('My::StoreIntegration'),
      ],
      [!!0, !!0, undef];
  };

  # E.g. the response of a request sent before init replaced the client
  it 'lets go of its client, also bound to an instrumentation' => sub {
    my $gone = new_client(integrations => [My::StoreIntegration->new]);
    my $instrumentation = Sentry::SDK->with_isolation_scope(sub ($isolation) {
      $isolation->set_client($gone);
      my $context = Sentry::Internal::CallContext->current;
      return $context->integration('My::StoreIntegration')->instrumentation(
        $context,
      );
    });
    my $client = $gone;
    weaken $client;
    undef $gone;

    is_deeply [$client, $instrumentation->context->client->is_active],
      [undef, !!0];
  };
};

describe 'The epoch of call contexts' => sub {
  my $other;
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    fresh_scopes(new_client());
    $other = new_client();
  };

  # One advance more than these, at most: a context resolved before is
  # resolved again
  my sub advances($code) {
    my $before = Sentry::Internal::CallContext::Epoch::current();
    $code->();
    return Sentry::Internal::CallContext::Epoch::current() != $before;
  }

  it 'stays while neither init nor set_client came' => sub {
    is_deeply
      [
        advances(sub {
          Sentry::SDK->with_scope(sub ($) { Sentry::SDK->add_breadcrumb({}) });
        }),
      ],
      [!!0];
  };

  it 'advances with init, set_client and a scope with a client of its own' => sub {
    is_deeply
      [
        advances(sub {
          Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
        }),
        advances(sub { Sentry::Scope->get_global_scope->set_client($other) }),
        advances(sub {
          Sentry::SDK->with_isolation_scope(sub ($isolation) {
            $isolation->set_client($other);
          });
        }),
      ],
      [!!1, !!1, !!1];
  };
};

describe 'An integration two clients use' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'records each call with the options of the client making it' => sub {
    my $shared = My::StoreIntegration->new;
    my $private = fresh_scopes(new_client(integrations => [$shared]));
    my $open = new_client(integrations => [$shared], send_default_pii => 1);

    My::Store->fetch('user-42');
    Sentry::SDK->with_isolation_scope(sub ($isolation) {
      $isolation->set_client($open);
      My::Store->fetch('user-43');
      Sentry::SDK->capture_message('open');
    });
    Sentry::SDK->capture_message('private');

    is_deeply [breadcrumbs_sent($private), breadcrumbs_sent($open)],
      [[['a key']], [['a key', 'user-43']]];
  };
};

describe 'An instrumentation bound to a call' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  # E.g. the response of a non-blocking request, handled after the
  # application switched clients
  it 'records later parts of the call under the client that made it' => sub {
    my $integration = My::StoreIntegration->new;
    my $own = fresh_scopes(new_client(denylist => ['order_note']));
    my $context = Sentry::Internal::CallContext->current;
    my $instrumentation = $integration->instrumentation($context);
    Sentry::Scope->get_global_scope->set_client(new_client());

    $instrumentation->add_breadcrumb({
      category => 'store',
      data => { order_note => 'ring twice' },
    });

    is_deeply
      [
        refaddr $instrumentation->context,
          Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{data},
      ],
      [refaddr $context, { order_note => '[Filtered]' }];
  };

  it 'adds the breadcrumbs of a later part by the options of the client of the call' => sub {
    my $own = fresh_scopes(
      new_client(before_breadcrumb => sub ($crumb, $) { undef }),
    );
    my $http = Sentry::Internal::CallContext->current->instrumentation(
      Sentry::Instrumentation->new,
    );
    Sentry::Scope->get_global_scope->set_client(new_client());

    $http->add_breadcrumb({ category => 'http', message => 'GET /items' });

    is_deeply(Sentry::Scope->get_isolation_scope->breadcrumbs, []);
  };

  it 'captures what a later part fails with by the client of the call' => sub {
    my $own = fresh_scopes(new_client());
    my $http = Sentry::Internal::CallContext->current->instrumentation(
      Sentry::Instrumentation::HttpClient->new,
    );
    my $request = $http->request(GET => 'https://api.example.com/items');
    my $other = new_client();
    Sentry::Scope->get_global_scope->set_client($other);

    $http->record_response(undef, $request, status => 503);

    is_deeply [map { scalar messages($_)->@* } $own, $other], [1, 0];
  };

  it 'starts the spans of a later part by the options of the client of the call' => sub {
    my $own = fresh_scopes(
      new_client(traces_sample_rate => 1, ignore_spans => ['GET /items']),
    );
    my $root = Sentry::SDK->start_span({ name => 'job' });
    my $http = Sentry::Internal::CallContext->current->instrumentation(
      Sentry::Instrumentation::HttpClient->new,
    );
    Sentry::Scope->get_global_scope->set_client(
      new_client(traces_sample_rate => 1),
    );

    my $recording = $http->in_span(
      { op => 'http.client', description => 'GET /items' },
      sub ($span) { $span->is_recording },
    );
    $root->end;

    is_deeply [$recording], [!!0];
  };
  # E.g. a redirect the response of a non-blocking request asks for
  it 'propagates the trace of a later part under the options of its client' => sub {
    my $own = fresh_scopes(
      new_client(
        dsn => 'https://public@o42.ingest.example.com/1',
        release => '1.0',
      ),
    );
    my $http = Sentry::Internal::CallContext->current->instrumentation(
      Sentry::Instrumentation::HttpClient->new,
    );
    Sentry::Scope->get_global_scope->set_client(
      new_client(
        dsn => 'https://public@o42.ingest.example.com/1',
        release => '2.0',
      ),
    );

    my %headers;
    $http->propagate_trace(
      undef,
      'https://api.example.com/items',
      sub ($name, @value) {
        @value ? $headers{$name} = $value[0] : $headers{$name};
      },
    );

    is_deeply [$headers{baggage} =~ /sentry-release=([^,]+)/], ['1.0'];
  };

  # The span sent by streaming as it ends, its root by the client of the
  # call that started it, too
  it 'sends the spans of a later part by the client of the call' => sub {
    my $own = fresh_scopes(new_client(traces_sample_rate => 1));
    my $root = Sentry::SDK->start_span({ name => 'job' });
    my $http = Sentry::Internal::CallContext->current->instrumentation(
      Sentry::Instrumentation::HttpClient->new,
    );
    my $span = $http->start_child_span($root, {
      op => 'http.client',
      description => 'GET /items',
    });
    my $other = new_client(traces_sample_rate => 1);
    Sentry::Scope->get_global_scope->set_client($other);

    $span->end;
    $root->end;

    is_deeply
      [
        map {
          [
            sort map { $_->{name} } Sentry::Internal::Client::Cores->of(
              $_,
            )->transport->spans->@*,
          ]
        } $own, $other,
      ],
      [['GET /items', 'job'], []];
  };
};

describe 'A request made without begin' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    fresh_scopes(new_client());
  };

  it 'resolves its context when a phase needs one' => sub {
    my $request = Sentry::Instrumentation::Web::Request->new;

    is_deeply
      [
        $request->set_route('/users/:id')->finish(200)->finished,
        Sentry::SDK->get_isolation_scope->transaction_name,
      ],
      [1, 'GET /users/:id'];
  };
};

describe 'A request in which a scope gets a client of its own' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'sends what was captured there with that client, its end with its own' => sub {
    my $own = fresh_scopes(new_client());
    my $other = new_client();

    in_request(sub {
      Sentry::SDK->logger->info('in the request');
      Sentry::SDK->with_isolation_scope(sub ($isolation) {
        $isolation->set_client($other);
        Sentry::SDK->capture_message('inside');
      });
      Sentry::SDK->capture_message('outside');
    });

    # The logs of a request are sent as it ends
    is_deeply
      [
        messages($own),
        messages($other),
        [
          map { $_->{body} } Sentry::Internal::Client::Cores->of(
            $own,
          )->transport->logs->@*,
        ],
      ],
      [['outside'], ['inside'], ['in the request']];
  };
};

runtests;
