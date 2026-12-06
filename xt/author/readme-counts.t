use FindBin ();
use lib "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use Sentry::Internal::Integration ();
use Test::More;

# The README states how many libraries get spans without code. Counted are
# the default integrations that instrument a library's calls; not counted
# are those of web frameworks and servers, loggers, event loops and the
# runtime (exceptions, commands), which the README lists apart. A new
# integration counts unless it is added here.
my %not_a_library = map { ("Sentry::Integration::$_" => 1) } qw(
  CGI CGIApplication FCGI ModPerl NetServer
  Log4perl MojoLog
  AnyEvent Coro Future IOAsync MojoIOLoop
  DieHandler HiddenFrames Modules Subprocess
);

my @unknown = grep { !Sentry::Internal::Integration->is_default($_) }
  sort keys %not_a_library;
is_deeply \@unknown, [], 'every excluded integration is a default one';

my $libraries
  = grep { !$not_a_library{$_} } Sentry::Internal::Integration->default_classes;

my $readme = do {
  my $path = "$FindBin::RealBin/../../.github/README.md";
  open my $fh, q{<:encoding(UTF-8)}, $path or die "Cannot read $path: $!\n";
  local $/ = undef;
  <$fh>;
};

my @stated = $readme =~ /\b(\d+) libraries\b/g;
is_deeply \@stated, [$libraries],
  "the README states the number of libraries once, as $libraries";

done_testing;
