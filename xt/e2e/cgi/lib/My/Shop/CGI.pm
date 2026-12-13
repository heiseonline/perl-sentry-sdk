# What every CGI script of the shop starts with: the SDK, unless the
# server runs it without, to compare the output
package My::Shop::CGI;

use strict;
use warnings;

sub import {
  return if $ENV{E2E_WITHOUT_SDK};
  require Sentry::SDK;
  Sentry::SDK->init({ traces_sample_rate => 1 });
  Sentry::SDK->set_tag(e2e_run => $ENV{HTTP_X_E2E_RUN}) if $ENV{HTTP_X_E2E_RUN};
  Sentry::SDK->set_attributes({ e2e_run => $ENV{HTTP_X_E2E_RUN} })
    if $ENV{HTTP_X_E2E_RUN};
}

1;
