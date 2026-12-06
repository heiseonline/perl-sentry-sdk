use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use File::Temp      ();
use Local::Cookbook qw(error_event);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

# The release the recipe's shell code exports in a fresh repository, and
# the commit it was made from
sub deploy () {
  my $dir = File::Temp->newdir;
  my $git = "git -C $dir -c user.name=Deploy -c user.email=deploy\@example.com";
  system("git init -q $dir && $git commit -q --allow-empty -m deploy") == 0
    or die "git failed\n";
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
