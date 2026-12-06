use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use CGI             ();
use Local::Cookbook qw(request_root_span);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

{

  package My::App;
  use Sentry::Base 'CGI::Application';

  use CGI::Application::Plugin::Sentry;

  sub setup ($self) {
    $self->mode_param('rm');
    $self->run_modes(
      map {
        my $mode = $_;
        (
          $mode => sub ($self) {
            Sentry::SDK->start_span({ name => "$mode work" })->end;
            return 'ok';
          }
        )
      } qw(ping list)
    );
  }
}

# A GET request of the run mode
sub request ($run_mode) {
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST           => 'example.com',
    REQUEST_METHOD      => 'GET',
    QUERY_STRING        => "rm=$run_mode",
  );
  CGI::initialize_globals();
  return My::App->new->run;
}

describe 'Recipe: drop a request once you know it is not worth tracing' => sub {
  it 'drops the request of the run mode, with its spans' =>
    { skip => Sentry::SDK->can('ignore_current_request')
      ? undef
      : 'needs Sentry::SDK->ignore_current_request (the tracing spec fixes)' }
    => sub {

      package My::App;
      eval main::recipe('drop-request-late') . "\n;1" or die $@;

      package main;

      my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
      request('ping');
      request('list');

      is_matching $sentry->spans,
      [
        request_root_span('list work',        is_segment     => !!0),
        request_root_span('GET My::App#list', parent_span_id => undef),
      ];
    };
};

runtests;
