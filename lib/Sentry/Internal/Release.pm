package Sentry::Internal::Release;
use Sentry::Internal::Base;

use File::Spec               ();
use List::Util               qw(any uniq);
use Sentry::Env              ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Try    qw(try_catch);

# What a deployment tells of the code it deployed, for an application that
# sets no release. No process is started (git would be one per init, also
# per CGI request), and a file that cannot be read is passed over, never
# fatal.

# Set by CI systems and platforms to the commit they build or run
use constant _COMMIT_VARIABLES =>
  qw(CI_COMMIT_SHA GITHUB_SHA SOURCE_VERSION HEROKU_SLUG_COMMIT);

# SHA-1, or SHA-256 of repositories made with --object-format=sha256
use constant _COMMIT_ID => qr/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/;

# Sentry refuses releases with these, and longer ones
use constant _NOT_IN_RELEASE    => qr{[/\\\r\n\t]};
use constant _MAX_RELEASE_CHARS => 200;

# What the files of a project root tell, read once per process: a worker
# goes on with the code it loaded when a deploy switches the directory
# under it (e.g. Capistrano's current symlink), and an application that
# initializes per request reads them once. [release, source] or [].
my %Of_root;

# The release found below $project_root (if given) or in the environment,
# undef if none
sub detect ($class, $project_root) {
  my @found;
  @found = (
    $Of_root{$project_root} //= [
      _first_found(
        ['REVISION' => sub { _revision_file($project_root) }],
        ['.git'     => sub { _git_commit($project_root) }],
      )
    ]
    )->@*
    if defined $project_root && length $project_root;
  @found = _first_found(map { _variable_source($_) } _COMMIT_VARIABLES)
    if !@found;
  my ($release, $source) = @found or return undef;
  logger->log("Release $release from $source", __PACKAGE__);
  return $release;
}

# The release and the name of the first source that has one, or ()
sub _first_found (@sources) {
  for my $source (@sources) {
    my ($name, $read) = $source->@*;
    my $release = try_catch(
      $read,
      sub ($error) {
        chomp $error;
        logger->log("No release from $name: $error", __PACKAGE__);
        return undef;
      }
    );
    return ($release, $name) if defined $release;
  }
  return ();
}

# Generic names such as SOURCE_VERSION may be set by others: only a
# commit id counts
sub _variable_source ($name) {
  return [
    $name => sub {
      my $value = Sentry::Env::get($name) // return undef;
      return _commit_id($value, $name);
    }
  ];
}

# Capistrano writes the deployed commit there; other deploy tools can, too
sub _revision_file ($root) {
  my $release = _first_line(File::Spec->catfile($root, 'REVISION'))
    // return undef;
  die "not a release Sentry takes: $release\n"
    if $release =~ _NOT_IN_RELEASE
    || $release eq '.'
    || $release eq '..'
    || length $release > _MAX_RELEASE_CHARS;
  return $release;
}

# The commit checked out, read as git stores it: HEAD names a branch (a
# file of refs/ or a line of packed-refs) or, detached, the commit. A
# worktree or submodule has a .git file naming its git directory, whose
# branches may be in the common directory of the repository.
sub _git_commit ($root) {
  my $git_dir = _git_dir($root) // return undef;
  my $head    = _first_line(File::Spec->catfile($git_dir, 'HEAD'))
    // die "$git_dir has no HEAD\n";
  my ($ref) = $head =~ /\Aref: (.+)\z/
    or return _commit_id($head, "HEAD of $git_dir");
  die "$git_dir: HEAD names no branch: $ref\n"
    if $ref !~ m{\Arefs/} || any { $_ eq '..' } split m{/}, $ref;
  my $common_dir = _common_dir($git_dir);
  die "$common_dir keeps its refs in a reftable, which is not read\n"
    if -d File::Spec->catdir($common_dir, 'reftable');
  for my $dir (uniq $git_dir, $common_dir) {
    my $commit = _first_line(File::Spec->catfile($dir, split m{/}, $ref));
    return _commit_id($commit, $ref) if defined $commit;
  }
  my $commit = _packed_ref($common_dir, $ref);
  return defined $commit ? _commit_id($commit, $ref) : undef;    # no commit yet
}

sub _git_dir ($root) {
  my $dot_git = File::Spec->catfile($root, '.git');
  return $dot_git if -d $dot_git;
  return undef    if !-e $dot_git;
  my $line = _first_line($dot_git) // '';
  my ($dir) = $line =~ /\Agitdir: (.+)\z/
    or die "$dot_git names no git directory\n";
  return File::Spec->rel2abs($dir, $root);
}

sub _common_dir ($git_dir) {
  my $dir = _first_line(File::Spec->catfile($git_dir, 'commondir'))
    // return $git_dir;
  return File::Spec->rel2abs($dir, $git_dir);
}

sub _packed_ref ($common_dir, $ref) {
  my $path = File::Spec->catfile($common_dir, 'packed-refs');
  return undef if !-e $path;
  open my $fh, '<', $path or die "Cannot read $path: $!\n";
  my @lines = <$fh>;
  close $fh or die "Cannot read $path: $!\n";
  for my $line (@lines) {
    chomp $line;
    my ($commit, $name) = split / /, $line, 2;
    return $commit if defined $name && $name eq $ref;
  }
  return undef;
}

sub _commit_id ($value, $what) {
  return $value if $value =~ _COMMIT_ID;
  die "$what is no commit id: $value\n";
}

# The first line of a file without surrounding white space, undef if the
# file does not exist or the line is empty; dies if it cannot be read
sub _first_line ($path) {
  return undef if !-e $path;
  open my $fh, '<', $path or die "Cannot read $path: $!\n";
  my $line = <$fh>;
  close $fh or die "Cannot read $path: $!\n";
  return undef if !defined $line;
  $line =~ s/\A\s+|\s+\z//g;
  return length $line ? $line : undef;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Release - Internal: the release a deployment tells of

=head1 SYNOPSIS

  my $release = Sentry::Internal::Release->detect($project_root);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
release of an application that sets none (L<Sentry::SDK/"release">): with
a C<project_root>, the first line of its F<REVISION> file, else the commit
checked out in its F<.git> (read from the files, without running git);
else the first of C<CI_COMMIT_SHA>, C<GITHUB_SHA>, C<SOURCE_VERSION> and
C<HEROKU_SLUG_COMMIT>. C<undef> if none says anything. A file that cannot
be read is passed over, with a line of debug output.

=cut
