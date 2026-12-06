package Sentry::Internal::DataScrubber::Body;
use Sentry::Internal::Base;

use Exporter   qw(import);
use Hash::Util qw(lock_hashref_recurse);

our @EXPORT_OK = qw(fits least_json_length max_body_size);

use constant _MAX_BODY_SIZE =>
  lock_hashref_recurse({ none => 0, small => 1_000, medium => 10_000 });

# A lower bound of the length of the unscrubbed data's JSON, counted only
# until it passes $max (undef: unlimited, nothing counted). Each value
# counts one at least, so that a cycle passes $max too.
sub least_json_length ($data, $max) {
  return 0 if !defined $max;
  my ($length, @todo) = (0, $data);
  while (@todo && $length <= $max) {
    my $value = pop @todo;
    my $type  = ref $value;
    if ($type eq 'HASH') {
      $length += 1 + length for keys $value->%*;
      push @todo, values $value->%*;
    } elsif ($type eq 'ARRAY') {
      push @todo, $value->@*;
    }
    $length += !$type && defined $value ? 1 + length $value : 1;
  }
  return $length;
}

# Whether a body of $length bytes may be sent under max_request_body_size
sub fits ($setting, $length) {
  my $max = max_body_size($setting);
  return !defined $max || $length <= $max;
}

# In bytes, undef if unlimited
sub max_body_size ($size) {
  return undef if $size eq 'always';
  return exists _MAX_BODY_SIZE->{$size} ? _MAX_BODY_SIZE->{$size} : 0;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::DataScrubber::Body - Internal: the size of request bodies

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Whether a
request body fits L<Sentry::SDK/"max_request_body_size">.

=head1 FUNCTIONS

=head2 fits

  fits($max_request_body_size, $length);

=head2 max_body_size

The limit in bytes, C<undef> for none.

=head2 least_json_length

  least_json_length($data, $max);

A lower bound of the length of the data's JSON, counted only until it
passes C<$max>.

=cut
