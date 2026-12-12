use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Scopes                   qw(fresh_scopes);
use Scalar::Util                    qw(refaddr);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;
use Sentry::Integration::Base;
use Sentry::Internal::CallContext;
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

  sub fetch ($class, $key) { return "value of $key" }

  # Names the key only where the client making the call may send it
  package My::StoreIntegration;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install ($self) {
    $self->patch(
      'My::Store',
      'My::Store',
      'fetch',
      sub ($integration, $context, $orig, $class, $key) {
        $integration->instrumentation($context)->add_breadcrumb({
          category => 'store',
          message  => $context->options->send_default_pii ? $key : 'a key',
        });
        return $orig->($class, $key);
      }
    );
  }
}

sub new_client (%options) {
  my $client = Sentry::Client->new(
    options => {
      transport            => Sentry::Transport::Memory->new,
      default_integrations => 0,
      %options,
    }
  );
  Sentry::Internal::Client::Cores->of($client)->setup_integrations;
  return $client;
}

sub messages ($client) {
  return [map { $_->{message} }
      Sentry::Internal::Client::Cores->of($client)->transport->events->@*];
}

sub breadcrumbs_sent ($client) {
  return [map { [map { $_->{message} } $_->{breadcrumbs}{values}->@*] }
      Sentry::Internal::Client::Cores->of($client)->transport->events->@*];
}

sub in_request ($cb) {
  return Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
    my $request = Sentry::Instrumentation::Web::Request->begin(
      data => Sentry::Instrumentation::Web::RequestData::Env->new(
        environment => { REQUEST_METHOD => 'GET', REQUEST_URI => '/' }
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
    $other  = new_client();
  };

  it 'is the client in effect with its options' => sub {
    my $context = Sentry::Internal::CallContext->current;

    is_deeply [map { refaddr $_ } $context->client, $context->options],
      [map { refaddr $_ } $client, $client->get_options];
  };

  it 'stays itself while neither init nor set_client came' => sub {
    my $context = Sentry::Internal::CallContext->current;
    Sentry::SDK->with_scope(sub ($) { Sentry::SDK->add_breadcrumb({}) });

    is refaddr($context->fresh), refaddr($context);
  };

  it 'is resolved again once set_client changed the client' => sub {
    my $context = Sentry::Internal::CallContext->current;
    Sentry::Scope->get_global_scope->set_client($other);

    is refaddr($context->fresh->client), refaddr($other);
  };

  it 'is resolved again once init made a client' => sub {
    my $context = Sentry::Internal::CallContext->current;
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });

    is refaddr($context->fresh->client), refaddr(Sentry::SDK->get_client);
  };

  it 'is resolved again after a scope with a client of its own' => sub {
    my $context = Sentry::Internal::CallContext->current;
    my $inside  = Sentry::SDK->with_isolation_scope(sub ($isolation) {
      $isolation->set_client($other);
      return $context->fresh;
    });

    is_deeply [map { refaddr $_->client } $inside, $context->fresh],
      [map { refaddr $_ } $other, $client];
  };
};

describe 'An integration two clients use' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'records each call with the options of the client making it' => sub {
    my $shared  = My::StoreIntegration->new;
    my $private = fresh_scopes(new_client(integrations => [$shared]));
    my $open    = new_client(integrations => [$shared], send_default_pii => 1);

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
    fresh_scopes(new_client(denylist => ['order_note']));
    my $context         = Sentry::Internal::CallContext->current;
    my $instrumentation = $integration->instrumentation($context);
    Sentry::Scope->get_global_scope->set_client(new_client());

    $instrumentation->add_breadcrumb(
      { category => 'store', data => { order_note => 'ring twice' } });

    is_deeply [
      refaddr $instrumentation->context,
      Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{data}
      ],
      [refaddr $context, { order_note => '[Filtered]' }];
  };
};

describe 'A request made without begin' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    fresh_scopes(new_client());
  };

  it 'resolves its context when a phase needs one' => sub {
    my $request = Sentry::Instrumentation::Web::Request->new;

    is_deeply [
      $request->set_route('/users/:id')->finish(200)->finished,
      Sentry::SDK->get_isolation_scope->transaction_name
      ],
      [1, 'GET /users/:id'];
  };
};

describe 'A request in which a scope gets a client of its own' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'sends what was captured there with that client, its end with its own' =>
    sub {
      my $own   = fresh_scopes(new_client());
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
      is_deeply [
        messages($own),
        messages($other),
        [
          map { $_->{body} }
          Sentry::Internal::Client::Cores->of($own)->transport->logs->@*
        ]
      ],
      [['outside'], ['inside'], ['in the request']];
    };
};

runtests;
