#!/usr/bin/perl
# A binary download: every byte must arrive as printed
use strict;
use warnings;
use lib '/app/cgi/lib';
use My::Shop::CGI;

binmode STDOUT;
print "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"bytes.bin\"\r\n\r\n";
print map { chr } 0 .. 255, reverse 0 .. 255;
