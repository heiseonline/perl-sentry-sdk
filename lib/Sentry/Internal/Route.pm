package Sentry::Internal::Route;
use Sentry::Internal::Base;

use Exporter qw(import);
use re       qw(regexp_pattern);

our @EXPORT_OK = qw(route_of_pattern);

my $Unescaped = qr/(?<!\\)((?:\\\\)*)/;

# Its parentheses balanced, escapes and all
my $Balanced = qr/(?<balanced>(?:[^()\\]++|\\.|\((?&balanced)\))*+)/s;

# A route by its pattern, as routing tables of regexes have it: compiled,
# stringified (e.g. as key of a hash) or as a string with compiled ones
# interpolated. Without anchors, which only say the pattern is whole, and
# without the flags perl writes around qr// ("(?^u:...)"): they only
# clutter the name. A route that is no regex (e.g. /users/:id) stays.
sub route_of_pattern ($route) {
  my $pattern = (regexp_pattern($route))[0] // "$route";
  $pattern =~ s/\A\(\?\^[a-z]*:$Balanced\)\z/$+{balanced}/;
  $pattern =~ s/$Unescaped\(\?\^[a-z]*:/$1(?:/g;
  $pattern =~ s/\A(?:\^|\\A)//;
  $pattern =~ s/$Unescaped(?:\$|\\[zZ])\z/$1/;
  return $pattern;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Route - Internal: routes of regex routing tables

=head1 SYNOPSIS

  use Sentry::Internal::Route qw(route_of_pattern);

  my $page = qr{(?:/\d+)?};
  route_of_pattern(qr{^/shop/(\d+)$page$});    # '/shop/(\d+)(?:(?:/\d+)?)'

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

=head1 FUNCTIONS

=head2 route_of_pattern

The route a regex stands for, as transactions are named after it: without
anchors and the flags of compiled regexes. Other routes are returned as
they are.

=cut
