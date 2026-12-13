use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Carp ();
use CGI;
use Devel::StackTrace;
use Local::Capture qw(stderr_of);
use Sentry::Instrumentation::Patcher;
use Sentry::SDK;
use Sentry::Transport::Memory;

# A process of its own: the integration is installed at the first init

{
  package My::CGIApp;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup($self) {
    $self->start_mode('observe');
    $self->run_modes(['observe']);
  }

  sub observe($self) {
    $main::Seen = {
      confess => Carp::longmess('confessed'),
      stack_trace => Devel::StackTrace->new->as_string,
    };
    return 'ok';
  }
}

# From the same line each time; addresses differ per run, the frames from
# the request helper on per test
sub request() {
  local $ENV{CGI_APP_RETURN_ONLY} = 1;
  local $ENV{REQUEST_METHOD} = 'GET';
  My::CGIApp->new(QUERY => CGI->new({}))->run;
  return {
    map {
      (
        $_ =>
          $main::Seen->{$_} =~
          s/\(0x[0-9a-f]+\)/(0xADDR)/gr =~
          s/^[^\n]*\bmain::request\b.*\z//mrs,
      )
    } keys $main::Seen->%*,
  };
}

sub init(%options) {
  Sentry::SDK->init({
    dsn => 'http://key@localhost/1',
    transport => Sentry::Transport::Memory->new,
    %options,
  });
  return;
}

my $Without_sdk = request();

describe 'Sentry::Integration::HiddenFrames with a version of Carp unknown' => sub {
  # Devel::StackTrace is cleaned anyway
  it 'leaves Carp alone, saying so' => sub {
    my $log = do {
      local $Carp::VERSION = '0.01';
      stderr_of { init(debug => 1) };
    };
    my $with_sdk = request();
    init(disabled_integrations => ['Sentry::Integration::HiddenFrames']);
    my $sdk_frames = request();

    is_deeply
      {
        log => [grep { /HiddenFrames/ } split /\n/, $log],
        patched => defined Sentry::Instrumentation::Patcher::wrapped_method(
          \&Carp::_cgc,
        ),
        seen => $with_sdk,
      },
      {
        log => [
          "[Sentry] Sentry::Integration::HiddenFrames: Carp's messages keep" .
            " the SDK's frames, unsupported version: Carp 0.01",
        ],
        patched => !!0,
        seen => {
          confess => $sdk_frames->{confess},
          stack_trace => $Without_sdk->{stack_trace},
        },
      };
  };
};

runtests;
