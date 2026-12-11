use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use File::Temp      ();
use Local::Cookbook qw(error_event);
use Local::Git      qw(environment_without_git);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Local::Scopes   qw(fresh_scopes);
use Sentry::SDK;
use Sentry::Test;

# The git commands below must not reach the repository of a GIT_DIR the
# test runs under
local %ENV = environment_without_git();

# A fresh repository with a commit, and the git command for it
sub repository () {
  my $dir = File::Temp->newdir;
  my $git = "git -C $dir -c user.name=Deploy -c user.email=deploy\@example.com";
  system("git init -q $dir && $git commit -q --allow-empty -m deploy") == 0
    or die "git failed\n";
  return ($dir, $git);
}

# The release the recipe's shell code exports in a fresh repository, and
# the commit it was made from
sub deploy () {
  my ($dir, $git) = repository();
  chomp(my $commit = `$git rev-parse --short=12 HEAD`);

  my $script = "$dir.sh";
  open my $fh, '>', $script or die $!;
  print {$fh} recipe('release-from-git') =~ s/\A#line .*\n//r,
    qq{printf %s "\$SENTRY_RELEASE"\n};
  close $fh or die $!;
  my $release = `cd $dir && sh $script`;
  unlink $script;
  return ($release, $commit);
}

describe 'Recipe: tag every error with the deployed version' => sub {
  # Without the breadcrumbs of the git commands of the test before
  before each => sub { fresh_scopes() };

  it 'sends the commit checked out in project_root' => sub {
    my ($dir, $git) = repository();
    chomp(my $commit = `$git rev-parse HEAD`);

    my $sentry = Sentry::Test->start;
    my $code   = recipe('release-from-git/project-root') =~ s{/srv/shop}{$dir}r;
    eval "$code\n;1" or die $@;
    Sentry::SDK->capture_exception("Payment failed\n");

    is_matching $sentry->events,
      [
        error_event(
          { type => 'Error', value => 'Payment failed' },
          release => $commit
        )
      ];
  };

  it 'sends the release of the deployed commit' => sub {
    my ($release, $commit) = deploy();
    is $release, "shop\@$commit";

    local $ENV{SENTRY_RELEASE} = $release;
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_exception("Payment failed\n");

    is_matching $sentry->events,
      [
        error_event(
          { type => 'Error', value => 'Payment failed' },
          release => $release
        )
      ];
  };
};

runtests;
