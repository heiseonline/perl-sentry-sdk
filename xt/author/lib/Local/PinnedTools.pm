package Local::PinnedTools;
use Sentry::Internal::Base;

use Exporter qw(import);
use Test::More ();

our @EXPORT_OK = qw(require_pinned);

# The style tools judge differently from release to release, so their tests
# only run them at the versions the cpanfile pins for development (installed
# into local/ by format-all, or cpanm --installdeps --with-develop .). Else
# they skip; in CI, which installs the pins, they fail instead: a skip there
# would hide that a check did not run.
sub require_pinned(@modules) {
  my $pins = eval {
    require Module::CPANfile;
    Module::CPANfile->load('cpanfile')->prereqs->requirements_for(qw(
      develop requires
    ));
  } or _skip('Module::CPANfile is needed to read the pinned versions');

  for my $module (@modules) {
    my $pinned =
      $pins->requirements_for_module($module) //
      die "The cpanfile pins no version of $module\n";
    eval {
      require (($module =~ s{::}{/}gr) . '.pm');
      1;
    } or _skip("$module is not installed, the cpanfile pins $pinned");
    my $version = $module->VERSION;
    $pins->accepts_module($module, $version) or
      _skip("$module $version is installed, the cpanfile pins $pinned");
  }
  return;
}

sub _skip($why) {
  die "$why\n" if $ENV{CI};
  Test::More::plan(skip_all => $why);
  return;
}

1;
