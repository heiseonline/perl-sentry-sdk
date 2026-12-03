#!/usr/bin/perl
# Dies after it printed its header and part of the page
use strict;
use warnings;
use lib '/app/cgi/lib';
use My::Shop::CGI;

$| = 1;
print "Content-Type: text/html\r\n\r\n<ul>\n<li>first</li>\n";
die "list broke off\n";
