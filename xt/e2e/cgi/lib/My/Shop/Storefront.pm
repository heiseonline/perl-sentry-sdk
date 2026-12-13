package My::Shop::Storefront;

use strict;
use warnings;
use parent 'CGI::Application';
use CGI::Application::Plugin::Sentry;
use Sentry::SDK;

sub cgiapp_init {
  $_[0]->param(sentry_options => { traces_sample_rate => 1 });
}

sub setup {
  my ($self) = @_;
  $self->start_mode('front');
  $self->run_modes(front => sub { "Welcome to the shop\n" });
}

sub cgiapp_prerun {
  my ($self) = @_;
  my $run = $self->query->http('X-E2E-Run');
  Sentry::SDK->set_tag(e2e_run => $run) if $run;
  Sentry::SDK->set_attributes({ e2e_run => $run }) if $run;
}

1;
