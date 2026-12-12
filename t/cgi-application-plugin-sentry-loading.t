use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(capture);
use Local::Mock    qw(stub stub_env);
use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::SDK;

# A process of its own: the plugin registers its callbacks once, when it is
# loaded, and the way it is loaded is what this test is about.

my $transport;
my @scopes_in_prerun;
my $process_isolation_scope = Sentry::SDK->get_isolation_scope;

{

  package My::Base;
  use Sentry::Internal::Base 'CGI::Application';

  # Common in applications; does not call import()
  use CGI::Application::Plugin::Sentry qw();

  sub cgiapp_init ($self) {
    $self->param(
      sentry_options => {
        dsn =>
          'https://ff21cbe6ddaf4314833eabd2075e38e3@example.com/foo/bar/2',
        traces_sample_rate => 1,
      }
    );
  }

  sub cgiapp_prerun ($self, $rm) {
    push @scopes_in_prerun,
      Sentry::SDK->get_isolation_scope == $process_isolation_scope
      ? 'process'
      : 'request';
  }

  sub setup ($self) {
    $self->start_mode('dies');
    $self->run_modes([qw(dies)]);
    $self->error_mode('error_page');
  }

  sub dies ($self) {
    die "oops\n";
  }

  sub error_page ($self, $error) {
    return 'error';
  }
}

{

  package My::App;
  use Sentry::Internal::Base 'My::Base';
}

{

  # Loads the plugin again, as applications sharing a process do
  package My::OtherApp;
  use Sentry::Internal::Base 'My::Base';

  use CGI::Application::Plugin::Sentry;
}

sub run_app ($class) {
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST           => 'example.com',
    REQUEST_METHOD      => 'GET',
  );
  delete local $ENV{SENTRY_DSN};
  my ($out, $err) = capture { $class->new->run };
  die $err if $err;
  return;
}

describe 'CGI::Application::Plugin::Sentry loaded without import' => sub {
  my $case = 0;

  before each => sub {
    $transport        = Mock::Sentry::Transport::HTTP->new;
    @scopes_in_prerun = ();

    # A client of its own per case (the plugin initializes again when a
    # SENTRY_* variable changes): what a client sends in batches, such as
    # spans, goes to the transport it was created with
    stub('Sentry::Internal::Client::Core', 'transport', sub {$transport});
    stub_env(SENTRY_DIST => 'case ' . ++$case);
  };

  for my $class (qw(My::Base My::App My::OtherApp)) {
    it "reports exceptions and requests of $class once" => sub {
      run_app($class);

      is_deeply [map { $_->type }
        map { $_->items->@* } $transport->envelopes->@*], ['event', 'span'];
    };

    it "starts the request of $class before cgiapp_prerun" => sub {
      run_app($class);

      is_deeply \@scopes_in_prerun, ['request'];
    };
  }
};

runtests;
