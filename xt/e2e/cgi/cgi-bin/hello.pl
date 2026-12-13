#!/usr/bin/perl
use strict;
use warnings;
use lib '/app/cgi/lib';
use My::Shop::CGI;
use CGI;

my $q = CGI->new;
print $q->header(-type => 'text/plain', -charset => 'utf-8'),
  'Hello, ',
  $q->param('name') // 'world',
  "\n";
