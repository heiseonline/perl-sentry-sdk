use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Plack::Middleware::SentrySDK; 1 }
    or Test::More::plan(skip_all => 'Plack is not installed');
}

use CGI ();
use DBI;
use Local::Sent qw(payloads_sent);
use Sentry::SDK;
use Sentry::Transport::Memory;

# A request passing several instrumented layers: the Plack middleware, a
# CGI::Application and DBI, each of which records a span around the next

{

  package My::App;
  use Sentry::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('lookup');
    $self->run_modes([qw(lookup)]);
  }

  sub lookup ($self) {
    my $dbh = DBI->connect('dbi:SQLite::memory:', '', '',
      { RaiseError => 1, PrintError => 0 });
    $dbh->do('SELECT * FROM missing');
  }
}

my $app = Plack::Middleware::SentrySDK->wrap(sub ($env) {
  local $ENV{CGI_APP_RETURN_ONLY} = 1;
  My::App->new(QUERY => CGI->new({}))->run;
  return [200, [], ['never']];
});

my $env = {
  REQUEST_METHOD    => 'GET',
  REQUEST_URI       => '/',
  PATH_INFO         => '/',
  QUERY_STRING      => '',
  SERVER_NAME       => 'example.com',
  SERVER_PORT       => 80,
  'psgi.url_scheme' => 'http',
};

describe 'An exception passing stacked integrations' => sub {
  my ($transport, @handled, $error);

  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });

    @handled = ();
    local $SIG{__DIE__} = sub ($message) { push @handled, $message };
    $error = eval { $app->({%$env}); 1 } ? undef : $@;
  };

  # DBI dies, CGI::Application dies with a message of its own
  it "runs the application's die handler once per die" => sub {
    is_deeply [
      [map {s/: .*//sr} @handled],
      $error
        =~ /\AError executing run mode 'lookup': DBD::SQLite::db do failed/
      ],
      [['DBD::SQLite::db do failed', "Error executing run mode 'lookup'"], !!1];
  };

  it 'finishes the spans of every layer as failed' => sub {
    my ($transaction)
      = grep { ($_->{type} // '') eq 'transaction' }
      payloads_sent($transport)->@*;
    is_deeply [
      $transaction->{contexts}{trace}{status},
      [map { [$_->{op}, $_->{status}] } $transaction->{spans}->@*]
      ],
      ['internal_error', [['db', undef], ['db', 'internal_error']]];
  };
};

runtests;
