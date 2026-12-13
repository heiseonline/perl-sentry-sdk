package Bench::CGIApp;
use Sentry::Internal::Base;

use parent 'CGI::Application';

sub setup($self) {
  $self->run_modes(hello => sub ($app) { 'hello' });
  $self->start_mode('hello');
  return;
}

1;
