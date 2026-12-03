package My::App;

# A CGI::Application that does not load CGI::Application::Plugin::Sentry
use strict;
use warnings;
use parent 'CGI::Application';

sub setup {
  my ($self) = @_;
  $self->start_mode('show');
  $self->run_modes([qw(show fails)]);
  return;
}

sub show {
  return 'shown';
}

sub fails {
  die "run mode failed\n";
}

1;
