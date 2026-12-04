#!/usr/bin/env perl
use Mojo::Base -strict, -signatures;

use Cwd ();
use Mojo::File;

# Mojo::File::curfile is missing in Mojolicious 8
my $dir;
BEGIN { $dir = Mojo::File->new(Cwd::realpath(__FILE__))->dirname }
use lib $dir->child('lib')->to_string,
  $dir->dirname->dirname->child('lib')->to_string;

use WebApp;

my $webapp = WebApp->new();
$webapp->psgi_app();
