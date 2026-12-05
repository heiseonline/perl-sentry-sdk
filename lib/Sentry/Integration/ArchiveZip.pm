package Sentry::Integration::ArchiveZip;
use Sentry::Base 'Sentry::Integration::Base';

use File::Basename       qw(basename);
use Sentry::DataScrubber ();

sub origin ($self) {'auto.file.archive_zip'}

# Archive::Zip's status codes: methods return them instead of dying
use constant _AZ_OK => 0;

# The methods that read, write or extract whole archives (or walk a
# directory tree), with the op of their span, and how they name the file
# they work on (a path, never a handle). Adding a single file or string is
# cheap: the data is read when the archive is written.
use constant _ARCHIVE_METHODS => {
  read                      => ['file.zip.read',    \&_first_argument],
  readFromFileHandle        => ['file.zip.read',    \&_second_argument],
  writeToFileNamed          => ['file.zip.write',   \&_first_argument],
  writeToFileHandle         => ['file.zip.write',   sub (@) {undef}],
  overwriteAs               => ['file.zip.write',   \&_first_argument],
  overwrite                 => ['file.zip.write',   \&_archive_file],
  extractTree               => ['file.zip.extract', \&_archive_file],
  extractMember             => ['file.zip.extract', \&_archive_file],
  extractMemberWithoutPaths => ['file.zip.extract', \&_archive_file],
  addTree                   => ['file.zip.add',     \&_root_argument],
  addTreeMatching           => ['file.zip.add',     \&_root_argument],
};

# Methods call each other (writeToFileNamed writeToFileHandle, extractTree
# extractToFileNamed per member): only the outermost gets a span
## no critic (Variables::ProhibitPackageVars)
our $In_operation = 0;
## use critic

sub install ($self) {
  my $archive = _ARCHIVE_METHODS;
  for my $method (sort keys $archive->%*) {
    my ($op, $file) = $archive->{$method}->@*;
    $self->patch(
      'Archive::Zip',
      'Archive::Zip::Archive',
      $method,
      sub ($integration, $orig, $zip, @args) {
        return $integration->_in_operation($op, $file->($zip, @args),
          $zip, sub { $orig->($zip, @args) });
      }
    );
  }

  # Applications extracting member by member
  $self->patch(
    'Archive::Zip',
    'Archive::Zip::Member',
    'extractToFileNamed',
    sub ($integration, $orig, $member, @args) {
      return $integration->_in_operation(
        'file.zip.extract', _name_argument($member, @args),
        undef,              sub { $orig->($member, @args) }
      );
    }
  );
  return;
}

sub _in_operation ($self, $op, $file, $zip, $code) {
  return $code->() if $In_operation;
  local $In_operation = 1;    ## no critic (Variables::ProhibitLocalVars)

  # Each returns a single status code, in any context: called in scalar
  # context, also when the application ignores it, the span gets it
  return scalar $self->in_span(
    { op => $op, defined $file ? (description => basename($file)) : (), },
    $code,
    sub ($span, $error, $status = undef) {
      return                     if !$span;
      $span->set_status('error') if defined $status && $status != _AZ_OK;
      $span->set_attributes(_data($file, $zip));
    }
  );
}

# As the file I/O spans of sentry-java: the path only with send_default_pii
sub _data ($file, $zip) {
  my $pii  = Sentry::DataScrubber->from_current_client->send_default_pii;
  my $size = defined $file && -f $file ? -s _ : undef;
  return {
    $pii && defined $file ? ('file.path' => $file)            : (),
    defined $size         ? ('file.size' => $size)            : (),
    $zip ? ('file.zip.member_count' => $zip->numberOfMembers) : (),
  };
}

# Archive::Zip's methods take their arguments as a list or as one hash
sub _first_argument ($object, $first = undef, @) {
  return _path(ref $first eq 'HASH' ? $first->{filename} : $first);
}

sub _name_argument ($object, $first = undef, @) {
  return _path(ref $first eq 'HASH' ? $first->{name} : $first);
}

sub _second_argument ($object, $first = undef, $second = undef, @) {
  return _path(ref $first eq 'HASH' ? $first->{filename} : $second);
}

sub _root_argument ($object, $first = undef, @) {
  return _path(ref $first eq 'HASH' ? $first->{root} : $first);
}

# The file the archive was read from; a handle it was read from is named
# by its address
sub _archive_file ($zip, @) {
  my $file = _path($zip->fileName);
  return defined $file && $file !~ /\A(?:[\w:]+=)?GLOB\(0x/ ? $file : undef;
}

sub _path ($file) {
  return defined $file && !ref $file && length $file ? $file : undef;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::ArchiveZip - Spans for Archive::Zip

=head1 DESCRIPTION

Enabled by default, once L<Archive::Zip> is loaded. Records the operations
of L<Archive::Zip> that read, write or extract whole archives as spans,
which would otherwise show up as unexplained gaps in traces:

=over

=item C<file.zip.read>

C<read> and C<readFromFileHandle> (and with them C<< Archive::Zip->new($file) >>)

=item C<file.zip.write>

C<writeToFileNamed>, C<writeToFileHandle>, C<overwrite> and C<overwriteAs>

=item C<file.zip.extract>

C<extractTree>, C<extractMember>, C<extractMemberWithoutPaths> and
C<extractToFileNamed> of file members

=item C<file.zip.add>

C<addTree> and C<addTreeMatching>, which walk a directory tree

=back

Adding single files, directories or strings gets no span: their data is
read when the archive is written. Operations calling each other (e.g.
C<writeToFileNamed> calls C<writeToFileHandle>) get one span.

The span is named after the file (its base name; after its op for a file
handle), as the file I/O spans of the other Sentry SDKs. Its attributes are
C<file.size> (in bytes, of the archive, or of the extracted file),
C<file.zip.member_count> (the members of the archive afterwards) and, only
with L<Sentry::SDK/"send_default_pii">, the path as given in C<file.path>.
Archive::Zip returns status codes instead of dying: a code other than
C<AZ_OK> gives the span the status C<error>. Return values and
the error handler of Archive::Zip are unchanged; the stack traces in
Archive::Zip's error messages show the SDK's frames between the
application and Archive::Zip.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.file.archive_zip>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
