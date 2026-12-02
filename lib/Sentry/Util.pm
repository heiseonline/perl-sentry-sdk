package Sentry::Util;
use Mojo::Base -strict, -signatures;

use Exporter   qw(import);
use UUID::Tiny qw(create_uuid_as_string UUID_V4);

our @EXPORT_OK = qw(uuid4 truncate merge random random_hex);

my @HEX_DIGITS = ('0' .. '9', 'a' .. 'f');

sub uuid4 {
  my $uuid = create_uuid_as_string(UUID_V4);
  $uuid =~ s/-//g;
  return $uuid;
}

# The process that last seeded rand(). Not 0: reseeding in the process that
# loads us would destroy an srand() of the application.
my $Seeded_pid = $$;

# rand(), but forked workers don't repeat the sequence of their parent (and
# with it its ids and sampling decisions)
sub random () {
  if ($Seeded_pid != $$) {
    srand();
    $Seeded_pid = $$;
  }

  return rand;
}

# Trace and span ids must be fully random; uuid4 substrings contain fixed
# version bits
sub random_hex ($length) {
  return join '', map { $HEX_DIGITS[random() * @HEX_DIGITS] } 1 .. $length;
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
