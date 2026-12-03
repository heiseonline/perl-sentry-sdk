use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use CGI;
use Capture::Tiny qw(capture);
use Sentry::SDK;
use Sentry::Transport::Memory;

# A process of its own: no application here loads
# CGI::Application::Plugin::Sentry, as in applications that cannot be changed

my $transport;

{

  package My::Plain;
  use Sentry::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('hello');
    $self->run_modes([qw(hello dies)]);
  }

  sub hello ($self) {
    Sentry::SDK->capture_message('hello');
    return 'hello';
  }

  sub dies ($self) { die "oops\n" }
}

{

  package My::DyingSetup;
  use Sentry::Base 'My::Plain';

  sub setup ($self) { die "setup failed\n" }
}

sub run_app ($class, %env) {
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST           => 'example.com',
    REQUEST_METHOD      => 'GET',
    %env,
  );
  CGI::initialize_globals();
  my ($out, $err, $response) = capture { $class->new->run };
  return $response;
}

sub _exception ($event) {
  return $event->{exception} ? $event->{exception}{values}[-1] : {};
}

sub summaries () {
  return [
    map { {
      type      => $_->{type} // 'event',
      name      => $_->{transaction},
      message   => $_->{message} // _exception($_)->{value},
      mechanism => _exception($_)->{mechanism}{type},
      status    => $_->{contexts}{trace}{status},
    } } $transport->events->@*
  ];
}

describe 'Sentry::Integration::CGIApplication' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
  };

  it 'instruments applications without the plugin' => sub {
    run_app('My::Plain');

    is_deeply summaries,
      [
        {
          type      => 'event',
          name      => 'GET hello',
          message   => 'hello',
          mechanism => undef,
          status    => undef,
        },
        {
          type      => 'transaction',
          name      => 'GET hello',
          message   => undef,
          mechanism => undef,
          status    => 'ok',
        },
      ];
  };

  it 'captures exceptions of run modes' => sub {
    eval { run_app('My::Plain', QUERY_STRING => 'rm=dies'); 1 }
      and fail 'run must die';

    is_deeply [map { [$_->@{qw(type mechanism status)}] } summaries->@*],
      [
        ['event',       'auto.http.cgi_application', undef],
        ['transaction', undef,                       'internal_error'],
      ];
  };

  it 'captures exceptions while the application is created' => sub {
    my $error = eval { run_app('My::DyingSetup'); '' } // $@;

    is_deeply [$error,
      map { [$_->@{qw(type message mechanism)}] } summaries->@*],
      [
        "setup failed\n",
        ['event', 'setup failed', 'auto.http.cgi_application'],
      ];
  };

  it 'leaves the location of errors to the application' => sub {
    my $error
      = eval { run_app('My::Plain', QUERY_STRING => 'rm=missing'); '' } // $@;

    like $error,
      qr/No such run mode.* at \S*integration-cgi-application\.t line/;
  };

  it 'leaves applications alone when it is not enabled' => sub {
    Sentry::SDK->init({
      transport            => $transport,
      traces_sample_rate   => 1,
      default_integrations => 0,
    });

    is_deeply [run_app('My::Plain') =~ /(hello)\z/,
      scalar $transport->events->@*],
      ['hello', 1];
  };
};

runtests;
