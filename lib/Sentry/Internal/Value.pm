package Sentry::Internal::Value;
use Sentry::Internal::Base;

use B            ();
use Exporter     qw(import);
use Scalar::Util qw(blessed looks_like_number);

our @EXPORT_OK = qw(described is_finite_number is_number without_empty);

# A value as a warning or error message shows it
sub described ($value) {
  return 'undef'                            if !defined $value;
  return "'$value'"                         if !ref $value;
  return 'a ' . blessed($value) . ' object' if blessed $value;
  my $type = ref $value;
  return ($type =~ /\A[AEIOU]/ ? 'an' : 'a') . " $type reference";
}

# NaN and infinity look like numbers, too ("inf", 9**9**9); only finite
# ones equal themselves after subtracting themselves
sub is_finite_number ($value) {
  return
       defined $value
    && !ref $value
    && looks_like_number($value)
    && $value - $value == 0;
}

# A number to JSON encoders, which tell numbers from strings by these flags
sub is_number ($value) {
  my $flags = B::svref_2object(\$value)->FLAGS;
  return !!($flags & (B::SVp_IOK | B::SVp_NOK) && !($flags & B::SVp_POK));
}

# A copy of the hash without undefined values, empty hashes and arrays: the
# SDK sends no fields it has no value for
sub without_empty ($hash) {
  return { map { ($_ => $hash->{$_}) }
    grep { _has_value($hash->{$_}) } keys $hash->%* };
}

sub _has_value ($value) {
  return !!0          if !defined $value;
  return !!$value->%* if ref $value eq 'HASH';
  return !!$value->@* if ref $value eq 'ARRAY';
  return !!1;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Value - Internal: what kind of value a value is

=head1 SYNOPSIS

  use Sentry::Internal::Value qw(described is_finite_number without_empty);

  croak 'Not a rate: ' . described($rate) if !is_finite_number($rate);
  my $fields = without_empty({ id => 1, name => undef, tags => {} });

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

=head1 FUNCTIONS

=head2 described

A value as messages show it: C<undef>, C<'text'>, C<a My::Class object>,
C<an ARRAY reference>.

=head2 is_finite_number

Whether a value is a number other than NaN and infinity.

=head2 is_number

Whether JSON encoders write a value as number: it was used as a number
and never as string.

=head2 without_empty

A copy of a hash without undefined values, empty hashes and empty arrays.

=cut
