package My::App;

# A CGI::Application that does not load CGI::Application::Plugin::Sentry
use strict;
use warnings;
use parent 'CGI::Application';

sub setup {
  my ($self) = @_;
  $self->start_mode('show');
  $self->run_modes([qw(show fails exits)]);
  return;
}

sub show {
  return 'shown';
}

sub fails {
  die "run mode failed\n";
}

# Under ModPerl::Registry, exit dies with an exception to end the script,
# which CGI::Application turns into an error
sub exits {
  exit;
}

1;
