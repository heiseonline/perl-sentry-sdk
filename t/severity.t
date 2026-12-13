use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Sentry::Severity qw(:all);
use Test::More;

# Code compiled under strict, as the application's: the error it dies with
sub compile_error($code) {
  return eval "use strict; my \$cb = sub { $code }; 1"
    ? undef
    : $@ =~ s/ at .*//sr;
}

is_deeply [FATAL, ERROR, WARNING, INFO, DEBUG],
  [qw(fatal error warning info debug)];

is_deeply
  [
    compile_error('Sentry::Severity::WARNNG'),
    compile_error('package Other; use Sentry::Severity qw(WARNNG)') =~
      s/\n.*//sr,
    compile_error('Sentry::Severity::WARNING'),
  ],
  [
    'Bareword "Sentry::Severity::WARNNG" not allowed while "strict subs" in use',
    '"WARNNG" is not exported by the Sentry::Severity module',
    undef,
  ];

done_testing;
