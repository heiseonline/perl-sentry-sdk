#!/usr/bin/perl
# CGI::Application::Dispatch picks the application and run mode by path.
# The application is loaded before dispatching: its plugin sets up the SDK,
# which has to see the rule that matched.
use strict;
use warnings;
use lib '/app/cgi/lib';
use CGI::Application::Dispatch;
use My::Shop::Storefront;

CGI::Application::Dispatch->dispatch(
  prefix => 'My::Shop',
  table  => [
    'storefront/front' => { app => 'storefront', rm => 'front' },
    ':app/:rm'         => {},
  ],
);
