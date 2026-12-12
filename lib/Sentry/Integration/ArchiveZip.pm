package Sentry::Integration::ArchiveZip;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation::Local qw(local_value);
use Sentry::Internal::SpanStatus   ();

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
    $self->patch('Archive::Zip', 'Archive::Zip::Archive', $method,
      _phases(sub ($zip, @args) { ($op, $file->($zip, @args)) }));
  }

  # Applications extracting member by member
  $self->patch(
    'Archive::Zip',
    'Archive::Zip::Member',
    'extractToFileNamed',
    _phases(
      sub ($member, @args) {
        ('file.zip.extract', _name_argument($member, @args));
      }
    )
  );
  return;
}

# $operation->(@args): the op and the file of the call. Each method returns
# a single status code, in any context: called in scalar context, also when
# the application ignores it, the span gets it.
sub _phases ($operation) {
  return {
    before => sub ($integration, $context, @args) {
      return if $In_operation;
      my $nested          = local_value(\$In_operation, 1);
      my $instrumentation = $integration->instrumentation($context);
      my ($op, $file) = $operation->(@args);
      my $name = $instrumentation->scrubber->file_name($file);
      return {
        instrumentation => $instrumentation,
        file            => $file,
        nested          => $nested,
        span            => $instrumentation->start_span(
          { op => $op, defined $name ? (description => $name) : () }
        ),
      };
    },
    after => sub ($integration, $context, $state, $outcome) {
      my ($instrumentation, $span) = $state->@{qw(instrumentation span)};
      return if !$span;
      my $status = $outcome->value;
      $span->set_status(Sentry::Internal::SpanStatus::ERROR)
        if defined $status && $status != _AZ_OK;
      $instrumentation->set_attributes($span,
        _data($instrumentation, $state->{file}));
    },
    finally => sub ($integration, $context, $state, $outcome) {
      $state->{instrumentation}->end_span($state->{span}, $outcome);
    },
    scalar_in_void => 1,
  };
}

# The path only with send_default_pii
sub _data ($instrumentation, $file) {
  my $pii  = $instrumentation->context->options->send_default_pii;
  my $size = defined $file && -f $file ? -s _ : undef;
  return {
    $pii && defined $file ? ('file.path' => $file) : (),
    defined $size         ? ('file.size' => $size) : (),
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

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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

The span is named after the file, after its op for a file handle. File
names may name people or customers: only with
L<Sentry::SDK/"send_default_pii"> is it the base name, otherwise
C<[Filtered]> and the extension, e.g. C<[Filtered].zip> (see
L<Sentry::DataScrubber/"file_name">). Its attributes are C<file.size> (in
bytes, of the archive, or of the extracted file) and, only with
L<Sentry::SDK/"send_default_pii">, the path as given in C<file.path>.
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
