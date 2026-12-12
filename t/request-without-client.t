use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::IncomingTrace qw(TRACE_ID SPAN_ID INCOMING_BAGGAGE);
use Local::Scopes        qw(fresh_scopes);
use Sentry::SDK;
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;
use Sentry::Internal::TransactionSource;
use Sentry::Internal::Transport::Queue;
use Sentry::Transport::Memory;
use Sentry::Internal::Process ();

# A web integration serves requests whether the SDK has a client or not
# (no DSN, or initialized only during a request, as
# CGI::Application::Plugin::Sentry does). Without one, a request still runs
# in scopes of its own, and once a client is initialized during it, the
# request has what it would have had with a client from its start.

my %Env = (
  REQUEST_METHOD    => 'GET',
  REQUEST_URI       => '/hello?a=1',
  QUERY_STRING      => 'a=1',
  SERVER_NAME       => 'example.com',
  SERVER_PORT       => 80,
  HTTP_HOST         => 'example.com',
  HTTP_X_REQUEST_ID => 'abc-123',
  HTTP_SENTRY_TRACE => TRACE_ID . '-' . SPAN_ID . '-1',
  HTTP_BAGGAGE      => INCOMING_BAGGAGE,
  'psgi.url_scheme' => 'http',
);

# Runs $cb in a request as a web integration serves it
sub in_request ($cb) {
  return Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
    my $request = Sentry::Instrumentation::Web::Request->begin(
      data => Sentry::Instrumentation::Web::RequestData::Env->new(
        environment => {%Env}
      ),
      name   => 'GET /hello',
      source => Sentry::Internal::TransactionSource::URL,
    );
    my @result = $cb->($request);
    $request->finish(200)->release;
    return @result;
  });
}

sub scope_data ($scope) {
  return {
    tags     => $scope->tags,
    user     => $scope->user,
    contexts => $scope->contexts,
    extra    => $scope->extra,
  };
}

describe 'A request without client' => sub {
  before each => sub { fresh_scopes() };
  after each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'keeps the data set in it to itself' => sub {
    in_request(sub ($) {
      Sentry::SDK->set_tag(tenant => 'acme');
      Sentry::SDK->set_user({ id => 42 });
      Sentry::SDK->set_context(order => { id => 1 });
      Sentry::SDK->set_extra(step => 'pay');
    });

    is_deeply [
      map { scope_data($_) } Sentry::SDK->get_isolation_scope,
      Sentry::SDK->get_current_scope
      ],
      [({ tags => {}, user => undef, contexts => {}, extra => {} }) x 2];
  };

  it 'is the current request, under its name, until it is finished' => sub {
    my ($during, $request) = in_request(sub ($request) {
      my $isolation = Sentry::SDK->get_isolation_scope;
      return (
        {
          current => Sentry::Instrumentation::Web::Request->current
            == $request->request,
          name   => $isolation->transaction_name,
          source => $isolation->transaction_source,
          method => $isolation->request->data->method,
        },
        $request
      );
    });

    is_deeply [$during, Sentry::Instrumentation::Web::Request->current],
      [
        {
          current => !!1,
          name    => 'GET /hello',
          source  => 'url',
          method  => 'GET'
        },
        undef
      ];
  };

  # A root span that records nothing: once a client is initialized during
  # the request, spans started in it are not recorded either
  it 'gets no client by being served, and a span not recording' => sub {
    my @during = in_request(sub ($) {
      my $span = Sentry::SDK->get_current_span;
      return (Sentry::SDK->get_client->is_active,
        ref $span, $span->is_recording, Sentry::SDK->get_traceparent);
    });

    is_deeply \@during, [!!0, 'Sentry::Tracing::NoopSpan', !!0, undef];
  };

  describe 'whose client is initialized during it' => sub {
    my ($transport, %during);

    before each => sub {
      $transport = Sentry::Transport::Memory->new;
      %during    = ();
      Sentry::SDK->add_breadcrumb({ message => 'of the process' });
      in_request(sub ($) {
        Sentry::SDK->set_tag(set => 'before init');
        Sentry::SDK->set_user({ id => 42 });
        Sentry::SDK->init({
          transport => $transport, traces_sample_rate => 1 });
        Sentry::SDK->add_breadcrumb({ message => 'of the request' });
        Sentry::SDK->capture_message('oops');

        my $span = Sentry::SDK->start_span({ name => 'work' });
        %during = (
          recording   => $span->is_recording,
          traceparent => Sentry::SDK->get_traceparent
            =~ s/-\w{16}-/-<span>-/r,
          baggage => join(',', sort split /,/, Sentry::SDK->get_baggage),
        );
        $span->end;
      });
      Sentry::SDK->flush;
    };

    it 'gives its events the scope data, the request and its trace' => sub {
      my $event = $transport->events->[0];
      is_deeply {
        tags        => $event->{tags},
        user        => $event->{user},
        transaction => $event->{transaction},
        request     => { $event->{request}->%{qw(url method query_string)} },
        trace_id    => $event->{contexts}{trace}{trace_id},
        breadcrumbs =>
          [map { $_->{message} } $event->{breadcrumbs}{values}->@*],
        },
        {
          tags        => { set => 'before init', request_id => 'abc-123' },
          user        => { id  => 42 },
          transaction => 'GET /hello',
          request     => {
            url          => 'http://example.com/hello',
            method       => 'GET',
            query_string => { a => 1 },
          },
          trace_id    => TRACE_ID,
          breadcrumbs => ['of the request'],
        };
    };

    it 'passes the incoming trace on, but records no spans of it' => sub {
      is_deeply [\%during, $transport->spans],
        [
          {
            recording   => !!0,
            traceparent => TRACE_ID . '-<span>-1',
            baggage     =>
            join(',', sort grep {/\Asentry-/} split /,/, INCOMING_BAGGAGE),
          },
          []
        ];
    };

    it 'leaves tracing the next request to the client' => sub {
      in_request(sub ($) { });
      Sentry::SDK->flush;

      is_deeply [map { $_->{name} } $transport->root_spans->@*],
        ['GET /hello'];
    };
  };
};

my $Has_stack;

BEGIN {
  $Has_stack = eval {
    require Plack::Middleware::SentrySDK;
    require CGI;
    require CGI::Application::Plugin::Sentry;
    1;
  };
}

{

  package My::PluginApp;
  use Sentry::Internal::Base $Has_stack ? 'CGI::Application' : -base;

  our $Transport;

  sub cgiapp_init ($self, @) {
    $self->param(
      sentry_options => { transport => $Transport, traces_sample_rate => 1 });
  }

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes([qw(hello)]);
  }

  sub hello ($self) {
    Sentry::SDK->capture_message('oops');
    return 'hello';
  }
}

# The plugin initializes the SDK at the first request, which the middleware
# (without options of its own) began without client
describe
  'CGI::Application::Plugin::Sentry under Plack::Middleware::SentrySDK' =>
  { skip => $Has_stack ? undef : 'Plack or CGI::Application missing' }  => sub {
    my $app;

    before all => sub {
      fresh_scopes();
      $My::PluginApp::Transport = Sentry::Transport::Memory->new;
      $app = Plack::Middleware::SentrySDK->wrap(sub ($env) {
        local %ENV = (%ENV, %Env, CGI_APP_RETURN_ONLY => 1);
        CGI::initialize_globals();
        my $body = My::PluginApp->new(QUERY => CGI->new)->run;
        return [200, ['Content-Type' => 'text/plain'], [$body]];
      });
    };

    after all => sub {
      Sentry::Internal::Process->reset_for_tests;
      Sentry::SDK->close;
    };

    it 'gives the events of that request its data, name and trace' => sub {
      # Closing the body ends the request
      Plack::Util::foreach($app->({%Env})->[2], sub ($) { });
      Sentry::SDK->flush;

      my $event = $My::PluginApp::Transport->events->[0];
      is_deeply [
        {
          tags        => $event->{tags},
          transaction => $event->{transaction},
          url         => $event->{request}{url},
          trace_id    => $event->{contexts}{trace}{trace_id},
        },
        $My::PluginApp::Transport->root_spans
      ],
      [
        {
          tags => {
            request_id     => 'abc-123',
            runmode        => 'hello',
            'cgiapp.class' => 'My::PluginApp',
          },
          transaction => 'GET My::PluginApp#hello',
          url         => 'http://example.com/hello',
          trace_id    => TRACE_ID,
        },
        []
      ];
    };
  };

runtests;
