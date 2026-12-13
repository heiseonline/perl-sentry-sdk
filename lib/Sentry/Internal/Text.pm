package Sentry::Internal::Text;
use Sentry::Internal::Base;

use Exporter                qw(import);
use Sentry::Internal::Value qw(is_number);

our @EXPORT_OK = qw(base_name truncate trim);

use constant _ELLIPSIS => '...';

# At most $max characters, the last ones replaced by an ellipsis; no limit
# for 0. Numbers are left alone, as JSON encoders tell them apart from
# strings by the same flags.
sub truncate ($string, $max = 0) {
  return $string
    if !defined $string || ref $string || !$max || is_number($string);

  return $string if length $string <= $max;

  # UTF-8 bytes (see Sentry::Internal::JSON) are cut between characters.
  # Other bytes are Latin-1, and stay so as characters: a cut may leave
  # bytes that are valid UTF-8.
  if (!utf8::is_utf8($string) && $string =~ /[\x80-\xff]/) {
    my $decoded = $string;
    if (utf8::decode($decoded)) { $string = $decoded }
    else                        { utf8::upgrade($string) }
    return $string if length $string <= $max;
  }

  return substr($string, 0, $max) if $max <= length _ELLIPSIS;
  return substr($string, 0, $max - length _ELLIPSIS) . _ELLIPSIS;
}

# The last component of a Unix or Windows path, undef if it has none
# (e.g. "/")
sub base_name ($path) {
  return undef if !defined $path;
  my $name = $path =~ s{[/\\]+\z}{}r =~ s{\A.*[/\\]}{}sr;
  return length $name ? $name : undef;
}

# Two anchored substitutions, which take linear time: an alternation like
# s/\A\s+|\s+\z//g tries \s+\z at every space, quadratic in the length
# of a run of inner spaces, and runs on attacker data (headers)
sub trim ($string) {
  return $string =~ s/\A\s+//r =~ s/\s+\z//r;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Text - Internal: shortens and trims strings

=head1 SYNOPSIS

  use Sentry::Internal::Text qw(truncate trim);

  truncate('abcdef', 5);    # 'ab...'
  trim("  a b \n");         # 'a b'

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

=head1 FUNCTIONS

=head2 truncate

  my $short = truncate($string, $max);

At most C<$max> characters, the last ones replaced by C<...>; no limit for
0. Numbers, references and C<undef> stay as they are. UTF-8 bytes are
counted and cut as characters.

=head2 trim

The string without leading and trailing whitespace, in time linear in its
length.

=cut
