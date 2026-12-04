#!/usr/bin/perl
# A CGI::Application run as CGI script; its plugin initializes the SDK
use strict;
use warnings;
use lib '/app/cgi/lib';
use My::Shop::Storefront;

My::Shop::Storefront->new->run;
