package Sentry::Util;
use Mojo::Base -strict, -signatures;

use Exporter     qw(import);
use UUID::Tiny ':std';

our @EXPORT_OK = qw(uuid4 truncate merge random_hex);

sub uuid4 {
  my $uuid = create_uuid_as_string(UUID_V4);
  $uuid =~ s/-//g;
  return $uuid;
}

my $Seeded_pid = 0;

# Trace and span ids must be fully random; uuid4 substrings contain fixed
# version bits
sub random_hex ($length) {

  # Forked workers would otherwise repeat the rand() sequence of the parent
  # and generate the same ids
  if ($Seeded_pid != $$) {
    srand();
    $Seeded_pid = $$;
  }

  return join '', map { sprintf '%x', int rand 16 } 1 .. $length;
}

sub truncate ($string, $max = 0) {
  return $string if (ref($string) || $max == 0);

  return length($string) <= $max ? $string : substr($string, 0, $max) . '...';
}

sub merge ($target, $source, $key) {
  $target->{$key}
    = { ($target->{$key} // {})->%*, ($source->{$key} // {})->%* };
}

1;
