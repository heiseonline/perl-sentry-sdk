package Sentry::Internal::StatusCodes;
use Sentry::Internal::Base -base;

use Hash::Util::FieldHash qw(fieldhash);
use List::Util            qw(any);

# HTTP status codes and inclusive ranges of them as [from, to], as the
# options failed_request_status_codes and trace_ignore_status_codes take
# them. Not a single code: [500, 599] would be two codes or a range.
has codes => (is => 'lazy', default => sub { [] });

use constant _STATUS_CODE => qr/\A[1-5][0-9]{2}\z/;
use constant _INVALID =>
  "not a list of HTTP status codes and ranges [from, to]\n";

# Dies with the reason if $value is no such list
sub parse ($class, $value) {
  die _INVALID if ref $value ne 'ARRAY';
  return $class->new(codes => [map { _parsed_code($_) } $value->@*]);
}

sub _parsed_code ($code) {
  my @range = ref $code eq 'ARRAY' ? $code->@* : ($code);
  die _INVALID
    if (ref $code && @range != 2)
    || any { !defined || ref || $_ !~ _STATUS_CODE } @range;
  die _INVALID if @range == 2 && $range[0] > $range[1];
  return ref $code ? [map { 0+ $_ } @range] : 0+ $code;
}

# Asked for per response: one per list, as validated in the options, which
# never change. A copy: holding the list itself would keep it, and with it
# its entry, alive forever.
fieldhash my %Of_codes;

sub of ($class, $codes) {
  return $Of_codes{$codes} //= $class->new(codes => [$codes->@*]);
}

sub contains ($self, $status) {
  return !!
    any { ref $_ ? $status >= $_->[0] && $status <= $_->[1] : $status == $_ }
    $self->codes->@*;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::StatusCodes - Internal: a set of HTTP status codes

=head1 SYNOPSIS

  my $codes = Sentry::Internal::StatusCodes->parse([404, [500, 599]]);
  $codes->contains(503);    # true

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. HTTP
status codes and inclusive ranges of them, as
L<Sentry::SDK/"failed_request_status_codes"> and
L<Sentry::SDK/"trace_ignore_status_codes"> take them.

=head1 ATTRIBUTES

=head2 codes

The codes and C<[from, to]> ranges, as numbers.

=head1 METHODS

=head2 parse

  my $codes = Sentry::Internal::StatusCodes->parse($value);

The set of a list of codes and ranges given as option. Dies with the
reason if it is none.

=head2 of

  my $codes = Sentry::Internal::StatusCodes->of($options->{trace_ignore_status_codes});

The set of a list already parsed, the same for the same list.

=head2 contains

  $codes->contains($status);

Whether the status is one of the codes or in one of the ranges.

=cut
