#!/usr/bin/env perl
# Checks the patches of supplement.json that name a line of Relay against
# Relay at the tag of versions.json: the line must still say what the
# patch quotes. After a bump of the tag, fix what it reports.
use v5.30;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use FindBin ();
use lib "$FindBin::RealBin/lib";
use File::Temp qw(tempdir);
use Local::PayloadSchema ();

my $tag = Local::PayloadSchema->read_json('versions.json')->{relay};
my $clone =
  $ENV{RELAY_CHECKOUT} //
  do {
    my $dir = tempdir(CLEANUP => 1);
    system(
      qw(git -c advice.detachedHead=false clone --quiet --depth 1 --branch),
      $tag,
      'https://github.com/getsentry/relay.git',
      $dir,
    ) == 0 or die "Cannot clone Relay $tag\n";
    $dir;
  };

my $failed = 0;
for my $patch (
  Local::PayloadSchema->read_json('supplement.json')->{patches}->@*,
) {
  next if !$patch->{relay};
  my ($file, $number) = $patch->{relay} =~ /\A(.+):([0-9]+)\z/ or
    die "Not file:line: $patch->{relay}\n";
  open my $fh, '<', "$clone/$file" or die "$file: $!\n";
  my @lines = <$fh>;
  my $line = $lines[$number - 1] // '';
  next if index($line, $patch->{line}) >= 0;
  $failed = 1;
  chomp $line;
  say "$patch->{relay}: expected '$patch->{line}', found '$line'";
}
say "Relay $tag: every patch matches" if !$failed;
exit $failed;
