package Fixture::AtGlobalDestruction;
use Sentry::Internal::Base;

use Exporter 'import';
use Local::Capture qw(capture);

our @EXPORT_OK = qw(output_at_global_destruction);

# What $code prints when objects perl destroys at the program's exit call
# it. Perl destroys them in an arbitrary order: of many, some come after
# the SDK's own objects are gone, as an application's (e.g. a database
# client's DEMOLISH) may.
sub output_at_global_destruction ($code) {
  my ($stdout, $stderr) = capture {
    system $^X, (map {"-I$_"} grep { !ref } @INC), '-e', <<~"PERL";
      use Sentry::Instrumentation ();
      use Sentry::Scope;
      package Probe {
        sub DESTROY { $code }
      }
      Sentry::Scope->get_client;
      our \@Probes = map { bless {}, 'Probe' } 1 .. 300;
      PERL
  };
  return $stdout . $stderr;
}

1;
