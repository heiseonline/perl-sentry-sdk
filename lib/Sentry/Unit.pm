package Sentry::Unit;
use Sentry::Internal::Base;

use Exporter qw(import);

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#units
use constant {
  NANOSECOND  => 'nanosecond',
  MICROSECOND => 'microsecond',
  MILLISECOND => 'millisecond',
  SECOND      => 'second',
  MINUTE      => 'minute',
  HOUR        => 'hour',
  DAY         => 'day',
  WEEK        => 'week',

  BIT      => 'bit',
  BYTE     => 'byte',
  KILOBYTE => 'kilobyte',
  KIBIBYTE => 'kibibyte',
  MEGABYTE => 'megabyte',
  MEBIBYTE => 'mebibyte',
  GIGABYTE => 'gigabyte',
  GIBIBYTE => 'gibibyte',
  TERABYTE => 'terabyte',
  TEBIBYTE => 'tebibyte',
  PETABYTE => 'petabyte',
  PEBIBYTE => 'pebibyte',
  EXABYTE  => 'exabyte',
  EXBIBYTE => 'exbibyte',

  RATIO   => 'ratio',
  PERCENT => 'percent',
};

our %EXPORT_TAGS = (
  duration =>
    [qw(NANOSECOND MICROSECOND MILLISECOND SECOND MINUTE HOUR DAY WEEK)],
  information => [qw(BIT BYTE KILOBYTE KIBIBYTE MEGABYTE MEBIBYTE GIGABYTE
    GIBIBYTE TERABYTE TEBIBYTE PETABYTE PEBIBYTE EXABYTE EXBIBYTE)],
  fraction => [qw(RATIO PERCENT)],
);
our @EXPORT_OK = map { $EXPORT_TAGS{$_}->@* } qw(duration information fraction);
$EXPORT_TAGS{all} = \@EXPORT_OK;

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Unit - The units Sentry supports for metrics and attributes

=head1 SYNOPSIS

  use Sentry::Unit qw(MILLISECOND BYTE);

  Sentry::SDK->metrics->distribution('response.time', $elapsed,
    { unit => MILLISECOND });

  Sentry::SDK->set_attributes(
    { 'upload.size' => { value => $bytes, unit => BYTE } });

  # Or without importing
  use Sentry::Unit ();
  Sentry::SDK->metrics->gauge('disk.free', $free,
    { unit => Sentry::Unit::GIBIBYTE });

=head1 DESCRIPTION

Constants of the
L<units Sentry supports|https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#units>,
so that a typo dies when perl compiles the code (under C<use strict>)
instead of sending a unit Sentry does not know. Units are not restricted
to these, as the
L<metrics spec|https://develop.sentry.dev/sdk/telemetry/metrics/#metrics-module>
demands: any text may be given, e.g. C<connection>.

Nothing is exported by default. The tags C<:duration>, C<:information>,
C<:fraction> and C<:all> export the constants of the lists below.

=head1 CONSTANTS

=over

=item Durations

C<NANOSECOND>, C<MICROSECOND>, C<MILLISECOND>, C<SECOND>, C<MINUTE>,
C<HOUR>, C<DAY>, C<WEEK>

=item Information

C<BIT>, C<BYTE>, C<KILOBYTE>, C<KIBIBYTE>, C<MEGABYTE>, C<MEBIBYTE>,
C<GIGABYTE>, C<GIBIBYTE>, C<TERABYTE>, C<TEBIBYTE>, C<PETABYTE>,
C<PEBIBYTE>, C<EXABYTE>, C<EXBIBYTE>

=item Fractions

C<RATIO>, C<PERCENT>

=back

Each is the unit's name in lowercase, e.g. C<MILLISECOND> is
C<millisecond>.

=head1 SEE ALSO

L<Sentry::Metrics>, L<Sentry::SDK/"set_attributes">

=cut
