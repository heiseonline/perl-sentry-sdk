use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find         ();
use File::Temp         qw(tempdir);
use Local::ModuleState qw(unregistered_state);
use Test::More;

# Module state belongs to the registry of Sentry::Internal::Process: a
# per-process value or a variable its resets forget. A forked child and
# Sentry::Internal::Process->reset_for_tests forget it by the same means,
# and no test resets a module of its own accord (see Local::ModuleState
# for what counts as state).
#
# Exempt is what no reset may forget: what is the same however often it is
# built, what lives as long as what the program installed, and the
# registries themselves. Each with its reason.
use constant {
  CACHE       => 'a cache: built again, it is the same',
  DECLARATION =>
    'declared by code as it loads (as with use constant): never again',
  INSTALLED  => 'lives as long as what the program installed, for good',
  TRANSIENT  => 'set only while a call runs',
  COUNTER    => 'a counter: only differences count',
  REGISTRY   => 'the registry of the module state',
  FOUNDATION => 'loaded before the registry, which is built on it',
};

my %EXEMPT = (
  'lib/Sentry/Instrumentation/Db/Sql.pm'  => { '%Parameterized' => CACHE },
  'lib/Sentry/Instrumentation/Patcher.pm' =>
    { '$Hook_installed' => INSTALLED },
  'lib/Sentry/Integration/AnyEvent.pm' =>
    { '$Send_due_timer' => INSTALLED, '%Wrapper' => INSTALLED },
  'lib/Sentry/Integration/CGIApplication.pm' =>
    { '$Before_request' => INSTALLED },
  'lib/Sentry/Integration/DieHandler.pm' =>
    { '%Rethrowing_prefixes' => INSTALLED, },
  'lib/Sentry/Integration/Logging.pm' => { '%Ignored' => CACHE },
  'lib/Sentry/Integration/Modules.pm' =>
    { '$Modules' => CACHE, '$Unversioned' => CACHE, '$Loaded' => CACHE },
  'lib/Sentry/Integration/Subprocess.pm' => {
    '$Previous_readpipe' => INSTALLED,
    '$Recording'         => INSTALLED,
    '%Readpipe'          => CACHE,
  },
  'lib/Sentry/Internal/Base.pm' => {
    '%Declared'          => DECLARATION,
    '%Unknown_arguments' => DECLARATION,
    '%Check'             => CACHE,
    '%warned'            => FOUNDATION,
    '%Attributes'        => DECLARATION,
  },
  'lib/Sentry/Internal/CallContext/Epoch.pm' => { '$Epoch'    => COUNTER },
  'lib/Sentry/Internal/Cache.pm'             => { '$Instance' => CACHE },
  'lib/Sentry/Internal/Clock.pm'             =>
    { '$Source' => 'set by Sentry::Test::Clock, held weakly: gone with it' },
  'lib/Sentry/Internal/Event.pm' => { '%Kinds' => CACHE },
  'lib/Sentry/Internal/Enum.pm'  =>
    { '%Instances' => DECLARATION, '%Of_value' => DECLARATION },
  'lib/Sentry/Internal/Exception.pm' => { '%Adapters' => DECLARATION },
  'lib/Sentry/Internal/Guard.pm'     => { '$Dies'     => COUNTER },
  'lib/Sentry/Internal/Id.pm'        =>
    { '$Source' => 'set by Sentry::Test::Ids, held weakly: gone with it' },
  'lib/Sentry/Internal/Client/Hooks.pm' => { '%Every_client' => DECLARATION },
  'lib/Sentry/Internal/Client/Scheduler.pm'       => { '%Loops' => INSTALLED },
  'lib/Sentry/Internal/Integration/CGI/Output.pm' => { '$Next'  => TRANSIENT },
  'lib/Sentry/Internal/Integration/CGIApplication/Dispatch.pm' =>
    { '$Owner' => INSTALLED },
  'lib/Sentry/Internal/JSON.pm' =>
    { '$Codec' => CACHE, '$True' => CACHE, '$False' => CACHE },
  'lib/Sentry/Internal/Process.pm' => {
    '$Pid'    => REGISTRY,
    '$Id'     => REGISTRY,
    '@Values' => REGISTRY,
    '$Dying'  => 'the process dies: nothing comes after',
  },
  'lib/Sentry/Internal/Tracing/SamplingDecision.pm' => { '%Shared' => CACHE },
  'lib/Sentry/Internal/Random.pm'                   =>
    { '$urandom' => CACHE, '$device' => CACHE, '$path' => TRANSIENT },
  'lib/Sentry/Internal/Release.pm'           => { '%Of_root' => CACHE },
  'lib/Sentry/Internal/Scope/Breadcrumbs.pm' => { '$Added'   => COUNTER },
  'lib/Sentry/Internal/Stacktrace.pm'        => {
    '%Frame_filters'     => DECLARATION,
    '%Sdk_files'         => DECLARATION,
    '%Layer_entries'     => DECLARATION,
    '%Template_packages' => DECLARATION,
    '$paths'             => CACHE,
    '$built_for'         => CACHE,
    '%Frame_rewriters'   => DECLARATION,
  },
  'lib/Sentry/Internal/Stacktrace/LocalVariables.pm' => {
    '%Hidden'         => DECLARATION,
    '%Own_names'      => CACHE,
    '%Has_own_string' => CACHE,
  },
  'lib/Sentry/Options.pm' =>
    { '@OPTIONS' => DECLARATION, '%OPTION' => DECLARATION },
  'lib/Sentry/Scope.pm' => {
    '$Global_scope' =>
      'the scopes, which init and Sentry::Scope->reset_scopes replace'
  },
);

# What the check finds, lest a broken one pass everything
my $fixture = tempdir(CLEANUP => 1) . '/Fixture.pm';
open my $fh, '>', $fixture or die "$fixture: $!\n";
print {$fh} <<'PERL';
package Fixture;
my %CONSTANT = (a => 1);
my @Built;
push @Built, 1;
my ($Pushed, @Spliced, %Deleted, $Incremented, $Listed, $Substituted);
my ($Through_reference, $Local, $Reset, $Reset_by_name, $Defaulted);
{
  my @In_block;
  sub block { push(@In_block, 1) }
}
sub change {
  push $Pushed->@*, 1;
  splice @Spliced, 0, 1;
  delete $Deleted{a};
  $Incremented++;
  ($Listed, my $other) = (1, 2);
  $Substituted =~ s/a/b/;
  $Through_reference->{a}[0] = 1;
  local $Local = 1;
  $Reset = $Reset_by_name = 1;
  $Defaulted //= 1;
  state %seen;
  $seen{a}++;
  state $read = 1;
  return $CONSTANT{a};
}
sub _forget { undef $Reset_by_name }
Sentry::Internal::Process->register_test_reset(0, 'a', sub { undef $Reset });
Sentry::Internal::Process->register_test_reset(0, 'b', \&_forget);
PERL
close $fh or die "$fixture: $!\n";
is_deeply [map { $_->{variable} } unregistered_state($fixture)],
  [
    qw($Pushed @Spliced %Deleted $Incremented $Listed $Substituted),
    qw($Through_reference $Defaulted @In_block %seen)
  ],
  'finds the module state';

my @files;
File::Find::find(
  { no_chdir => 1, wanted => sub { push @files, $_ if -f && /\.pm\z/ } },
  'lib');

my (@unregistered, %seen);
for my $file (sort @files) {
  for my $found (unregistered_state($file)) {
    my $variable = $found->{variable};
    $seen{$file}{$variable} = 1;
    push @unregistered, "$file:$found->{line}: $variable"
      if !$EXEMPT{$file}{$variable};
  }
}
is_deeply \@unregistered, [],
  'module state is in the registry of Sentry::Internal::Process';

my @stale = map {
  my $file = $_;
  map {"$file: $_"} grep { !$seen{$file}{$_} } sort keys $EXEMPT{$file}->%*
} sort keys %EXEMPT;
is_deeply \@stale, [], 'every exemption is still needed';

done_testing;
