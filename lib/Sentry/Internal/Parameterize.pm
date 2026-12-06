package Sentry::Internal::Parameterize;
use Sentry::Internal::Base;

use Exporter   qw(import);
use List::Util qw(any);

our @EXPORT_OK = qw(parameterize_segment parameterize_key);

# Path segments or key parts that look like an id or token become "*", as
# Sentry's clustering of URL names writes them; a file extension stays
# (e.g. "*.pdf")
sub parameterize_segment ($segment) {
  my ($stem, $extension) = $segment =~ /\A(.+?)(\.[a-z][a-z0-9]{0,4})?\z/s
    or return $segment;
  return '*' . ($extension // '') if _is_identifier($stem);
  return _is_identifier($segment) ? '*' : $segment;
}

# The parts of a key or path (separated by ":" or "/") that look like an id
# or token become "*"
sub parameterize_key ($key) {
  return undef if !defined $key;
  return join '', map { parameterize_segment($_) } split m{([:/])}, $key, -1;
}

use constant _UUID =>
  qr/\A[[:xdigit:]]{8}-(?:[[:xdigit:]]{4}-){3}[[:xdigit:]]{12}\z/;
use constant _MIN_HEX_ID     => 8;     # e.g. a commit or a short hash
use constant _MIN_TOKEN      => 20;    # random tokens, e.g. of a password reset
use constant _MIN_SLUG_WORDS => 2;     # e.g. "release-notes-2024"

sub _is_identifier ($segment) {
  return !!1 if $segment =~ /\A\d+\z/ || $segment =~ _UUID;
  return !!0 if $segment !~ /\d/;
  return !!1
    if length $segment >= _MIN_HEX_ID && $segment =~ /\A[[:xdigit:]]+\z/;
  return !!0 if _is_slug($segment);
  return length $segment >= _MIN_TOKEN && $segment =~ /\A[\w~.%=+-]+\z/;
}

# Words and numbers, e.g. "release-notes-2024"; random tokens mix cases
# and digits within a piece
sub _is_slug ($segment) {
  my @pieces = split /-/, $segment, -1;
  return !!0 if any { !/\A(?:[a-z]+|\d+)\z/ } @pieces;
  return _MIN_SLUG_WORDS <= grep {/\A[a-z]{2,}\z/} @pieces;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Parameterize - Internal: ids in names become "*"

=head1 SYNOPSIS

  use Sentry::Internal::Parameterize qw(parameterize_segment parameterize_key);

  parameterize_segment('3f9a1c2b.pdf');        # '*.pdf'
  parameterize_key('session:12345:cart');      # 'session:*:cart'

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Names of
spans and transactions must not hold ids: each would be a group of its
own. Parts that look like an id or token (numbers, UUIDs, hex strings of
8 digits or more, long random tokens; not words joined by C<->) become
C<*>, as Sentry's clustering writes them.

=head1 FUNCTIONS

=head2 parameterize_segment

A segment of a path, C<*> if it looks like an id; a file extension stays.

=head2 parameterize_key

A key or path with each part between C<:> and C</> parameterized.

=cut
