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
# in one place of the SDK, which says why, or of a test doing what
# applications do with them
my %THIRD_PARTY = (
  'lib/Sentry/Integration/DBIxClass.pm'      => [qw(_dbh _svp_generate_name)],
  'lib/Sentry/Integration/Redis.pm'          => [qw(__get_data)],
  't/integration-anyevent.t'                 => [qw(_feed)],
  't/integration-cgi-application-dispatch.t' => [qw(_parse_path)],
);

# TODO: the tests of the sender process call its private subroutines;
# they are being rewritten with the change of its protocol, which makes
# them test it through what it offers. Drop this exemption then.
my $PENDING = qr{\At/(?:lib/Local/SenderProcess\.pm|transport-sender-process-)};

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

# The tests, too: what they need is what users see, or a seam for tests
# the module documents
my @library = files_below(qr/\.pm\z/, 'lib');
my @tests   = grep { !/$PENDING/ } files_below(qr/\.(?:pm|pl|t)\z/, 't');
my @foreign = map  {"$_->{file}:$_->{line}: $_->{message}"} grep {
  my $found = $_;
  !grep { $_ eq $found->{name} } ($THIRD_PARTY{ $found->{file} } // [])->@*
  } foreign_private_calls([@library]),
  foreign_private_calls([@tests], [@library, @tests]);
is_deeply \@foreign, [], 'no package calls the private subroutines of another';

done_testing;
