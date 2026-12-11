use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use CGI;
use Local::Capture qw(capture);
use Sentry::Integration::CGIApplication;
use Sentry::SDK;
use Sentry::Transport::Memory;

# A process of its own: the integration without the others, e.g. without
# the die handler recording every throw

{

  package My::ErrorPage;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('fails');
    $self->run_modes([qw(fails)]);
    $self->error_mode('error_page');
  }

  sub fails ($self) { die "oops\n" }

  sub error_page ($self, $error) {
    $self->header_props(-status => 500);
    return 'error';
  }
}

sub run_app ($class) {
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST           => 'example.com',
    REQUEST_METHOD      => 'GET',
  );
  CGI::initialize_globals();
  my ($out, $err, $response) = capture { $class->new->run };
  return $response;
}

describe 'Sentry::Integration::CGIApplication alone' => sub {
  it 'reports each exception, also one like an earlier' => sub {
    my $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      transport            => $transport,
      default_integrations => 0,
      integrations         => [Sentry::Integration::CGIApplication->new],
    });
    run_app('My::ErrorPage');
    run_app('My::ErrorPage');

    is_deeply [map { $_->{exception}{values}[-1]{value} }
        $transport->events->@*], ['oops', 'oops'];
  };
};

runtests;
