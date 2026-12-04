#!/usr/bin/perl
use strict;
use warnings;
use lib '/app/cgi/lib';
use My::Shop::CGI;

print "Status: 404 Not Found\r\nContent-Type: text/plain\r\n\r\nno such product\n";
