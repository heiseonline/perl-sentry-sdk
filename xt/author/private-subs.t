use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find         ();
use Local::PrivateSubs qw(foreign_private_calls);
use Test::More;

# Subroutines with a leading underscore are called by their own package
# only: what another package needs is API with a name of its own, behaviour
# of the type it belongs to, or a hook (see Local::PrivateSubs for what is
# found and what not). Silencing Perl::Critic about it is no way out.

# Private API of other distributions, where they have no public one; each
# in one place of the SDK, which says why
my %THIRD_PARTY = (
  'lib/Sentry/Integration/DBIxClass.pm' => [qw(_dbh _svp_generate_name)],
  'lib/Sentry/Integration/Redis.pm'     => [qw(__get_data)],
);

# The files below the directories whose name matches $pattern, sorted
sub files_below ($pattern, @dirs) {
  my @files;
  File::Find::find(
    { no_chdir => 1, wanted => sub { push @files, $_ if -f && /$pattern/ } },
    @dirs);
  return sort @files;
}

# Neither in the tests
my @silenced;
for my $file (files_below(qr/\.(?:pm|pl|t)\z/, qw(lib t xt))) {
  open my $fh, '<', $file or die "Cannot read $file: $!\n";
  while (my $line = <$fh>) {
    push @silenced, "$file:$.: $line" if $line =~ /\#\#\s*no\s+critic\s*\([^)]*
        \b(?:ProtectPrivateSubs|ProhibitUnusedPrivateSubroutines)\b/x;
  }
}
is_deeply \@silenced, [], 'no private subroutine is exempt from Perl::Critic';

my @foreign = map {"$_->{file}:$_->{line}: $_->{message}"} grep {
  my $found = $_;
  !grep { $_ eq $found->{name} } ($THIRD_PARTY{ $found->{file} } // [])->@*
} foreign_private_calls([files_below(qr/\.pm\z/, 'lib')]);
is_deeply \@foreign, [], 'no package calls the private subroutines of another';

done_testing;
