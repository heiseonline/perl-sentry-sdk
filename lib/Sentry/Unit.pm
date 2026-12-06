package Sentry::Unit;
use Sentry::Base -base;

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#units

sub Nanosecond  {'nanosecond'}
sub Microsecond {'microsecond'}
sub Millisecond {'millisecond'}
sub Second      {'second'}
sub Minute      {'minute'}
sub Hour        {'hour'}
sub Day         {'day'}
sub Week        {'week'}

sub Bit      {'bit'}
sub Byte     {'byte'}
sub Kilobyte {'kilobyte'}
sub Kibibyte {'kibibyte'}
sub Megabyte {'megabyte'}
sub Mebibyte {'mebibyte'}
sub Gigabyte {'gigabyte'}
sub Gibibyte {'gibibyte'}
sub Terabyte {'terabyte'}
sub Tebibyte {'tebibyte'}
sub Petabyte {'petabyte'}
sub Pebibyte {'pebibyte'}
sub Exabyte  {'exabyte'}
sub Exbibyte {'exbibyte'}

sub Ratio   {'ratio'}
sub Percent {'percent'}

1;

=encoding utf8

=head1 NAME

Sentry::Unit - The units Sentry supports for metrics and attributes

=head1 SYNOPSIS

  Sentry::SDK->metrics->distribution('response.time', $elapsed,
    { unit => Sentry::Unit->Millisecond });

  Sentry::SDK->set_attributes(
    { 'upload.size' => { value => $bytes, unit => Sentry::Unit->Byte } });

=head1 DESCRIPTION

Each class method returns the name of a
L<unit Sentry supports|https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#units>,
so that a typo dies (no such method) instead of sending a unit Sentry
does not know. Units are not restricted to these, as the
L<metrics spec|https://develop.sentry.dev/sdk/telemetry/metrics/#metrics-module>
demands: any text may be given, e.g. C<connection>.

=head1 CONSTANTS

=over

=item Durations

C<Nanosecond>, C<Microsecond>, C<Millisecond>, C<Second>, C<Minute>,
C<Hour>, C<Day>, C<Week>

=item Information

C<Bit>, C<Byte>, C<Kilobyte>, C<Kibibyte>, C<Megabyte>, C<Mebibyte>,
C<Gigabyte>, C<Gibibyte>, C<Terabyte>, C<Tebibyte>, C<Petabyte>,
C<Pebibyte>, C<Exabyte>, C<Exbibyte>

=item Fractions

C<Ratio>, C<Percent>

=back

=head1 SEE ALSO

L<Sentry::Metrics>, L<Sentry::SDK/"set_attributes">

=cut
