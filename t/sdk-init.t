use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;
use Sentry::Internal::Process ();
use Sentry::Internal::TransactionSource;
use Sentry::SDK;
use Sentry::Transport::Memory;

# init builds the new client completely before it replaces the one in
# effect: what fails leaves the SDK as it was, or turns off only the part
# that failed

{
  package My::Working;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  sub install($self) {
    return;
  }
  has clients => (default => sub { [] });
  sub setup($self, $client) {
    push $self->clients->@*, $client;
    return;
  }

  package My::FailingInstall;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  sub setup_once($self) {
    die "cannot patch\n";
  }

  package My::FailingSetup;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  sub install($self) {
    return;
  }
  sub setup($self, $client) {
    die "cannot set up\n";
  }
}

sub options($transport, @more) {
  return {
    dsn => 'http://key@localhost/1',
    transport => $transport,
    default_integrations => 0,
    traces_sample_rate => 1,
    @more,
  };
}

sub messages($transport) {
  return [map { $_->{message} } $transport->events->@*];
}

describe 'Sentry::SDK->init' => sub {
  my $transport;

  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init(options($transport));
  };

  it 'keeps the client in effect if the options die' => sub {
    my $client = Sentry::SDK->get_client;
    my $died =
      !eval {
        Sentry::SDK->init({ dsn => 'no dsn' });
        1;
      };
    Sentry::SDK->capture_message('still sent');

    is_deeply
      [
        $died,
        Sentry::SDK->get_client == $client,
        $client->is_active,
        messages($transport),
      ],
      [!!1, !!1, !!1, ['still sent']];
  };

  it 'turns off an integration that fails to set up, once' => sub {
    my $working = My::Working->new;
    my ($client, @died);
    my $stderr = stderr_of {
      for (1 .. 2) {
        push @died,
          !eval {
            Sentry::SDK->init(
              options($transport, integrations => [
                My::FailingInstall->new,
                $working,
                My::FailingSetup->new,
              ]),
            );
            1;
          };
        $client //= Sentry::SDK->get_client;
      }
    };
    Sentry::SDK->capture_message('sent');

    is_deeply
      [
        \@died,
        [
          map { $_->is_disabled } qw(
            My::FailingInstall My::Working My::FailingSetup
          ),
        ],
        scalar $working->clients->@*,
        messages($transport),
        [$stderr =~ /^\[Sentry\] WARNING: (.*?)(?: at \S+ line \d+\.)?$/mg],
      ],
      [
        [!!0, !!0],
        [!!1, !!0, !!1],
        2,
        ['sent'],
        [
          'My::FailingInstall disabled: setup_once failed: cannot patch',
          'My::FailingSetup disabled: setup failed: cannot set up',
        ],
      ];
  };

  # The request goes on: what it captures from then on, its span included,
  # goes to the new client
  it 'hands a running request over to the new client' => sub {
    my $next = Sentry::Transport::Memory->new;
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = Sentry::Instrumentation::Web::Request->begin(
        data => Sentry::Instrumentation::Web::RequestData::Env->new(
          environment => {
            REQUEST_METHOD => 'GET',
            REQUEST_URI => '/cart',
            SERVER_NAME => 'example.com',
            SERVER_PORT => 80,
            'psgi.url_scheme' => 'http',
          },
        ),
        name => 'GET /cart',
        source => Sentry::Internal::TransactionSource::URL,
      );
      Sentry::SDK->capture_message('before');
      Sentry::SDK->init(options($next));
      Sentry::SDK->capture_message('after');
      $request->finish(200)->release;
    });
    Sentry::SDK->flush;

    is_deeply
      [
        map { [messages($_), [map { $_->{name} } $_->root_spans->@*]] }
          $transport,
          $next,
      ],
      [[['before'], []], [['after'], ['GET /cart']]];
  };
};

runtests;
