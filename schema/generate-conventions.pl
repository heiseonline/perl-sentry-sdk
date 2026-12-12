#!/usr/bin/env perl
# Writes conventions/attribute-types.json: the type of each attribute
# sentry-conventions defines, at the version of versions.json, which the
# conformance tests hold the attributes the SDK sends to.
use v5.30;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use FindBin ();
use lib "$FindBin::RealBin/lib";
use File::Find           qw(find);
use File::Temp           qw(tempdir);
use JSON::PP             ();
use Local::PayloadSchema ();

my $version
  = Local::PayloadSchema->read_json('versions.json')->{sentry_conventions};
my $clone = tempdir(CLEANUP => 1);
system(qw(git -c advice.detachedHead=false clone --quiet --depth 1 --branch),
  $version, 'https://github.com/getsentry/sentry-conventions.git', $clone)
  == 0
  or die "Cannot clone sentry-conventions $version\n";

my %types;
find(
  sub {
    return if !/\.json\z/;
    my $attribute = Local::PayloadSchema->decode_file($File::Find::name);
    $types{ $attribute->{key} } = $attribute->{type};
  },
  "$clone/model/attributes"
);

Local::PayloadSchema->write_json(
  'conventions/attribute-types.json',
  { version => $version, types => \%types }
);
