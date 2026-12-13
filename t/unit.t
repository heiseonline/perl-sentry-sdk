use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Sentry::Unit ();
use Test::More;

# What the tag exports into a package of its own
sub exported($tag) {
  my $package = "Local::Unit::$tag";
  eval "package $package; use Sentry::Unit qw(:$tag); 1" or die $@;
  no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
  return [
    sort map { $package->$_ }
      grep { defined &{"${package}::$_"} }
      @Sentry::Unit::EXPORT_OK,
  ];
}

is_deeply
  { map { ($_ => exported($_)) } qw(duration information fraction all) },
  {
    duration => [
      sort qw(nanosecond microsecond millisecond second minute hour day week),
    ],
    information => [
      sort qw(
        bit byte kilobyte kibibyte megabyte mebibyte gigabyte gibibyte terabyte
        tebibyte petabyte pebibyte exabyte exbibyte
      ),
    ],
    fraction => [qw(percent ratio)],
    all => [sort map { lc } @Sentry::Unit::EXPORT_OK],
  };

is_deeply
  [
    eval ('use strict; my $cb = sub { Sentry::Unit::MILISECOND }; 1')
      ? undef
      : $@ =~ s/ at .*//sr,
    Sentry::Unit::MILLISECOND,
  ],
  [
    'Bareword "Sentry::Unit::MILISECOND" not allowed while "strict subs" in use',
    'millisecond',
  ];

done_testing;
