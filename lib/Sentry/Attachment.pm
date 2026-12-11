package Sentry::Attachment;
use Sentry::Internal::Base -base;

use Carp                       qw(croak);
use File::Basename             qw(basename);
use Scalar::Util               qw(blessed);
use Sentry::Envelope::Item     ();
use Sentry::Internal::ItemType ();
use Sentry::Internal::Logger   qw(logger);
use Sentry::Internal::Text     qw(base_name);
use Sentry::Internal::Try      qw(try_catch);

# https://develop.sentry.dev/sdk/telemetry/attachments/

has [qw(path bytes filename content_type attachment_type)];

# Sentry shows text, JSON and images in its UI by their content type; it
# assumes application/octet-stream for others
use constant _CONTENT_TYPES => {
  csv  => 'text/csv',
  gif  => 'image/gif',
  htm  => 'text/html',
  html => 'text/html',
  jpeg => 'image/jpeg',
  jpg  => 'image/jpeg',
  json => 'application/json',
  log  => 'text/plain',
  pdf  => 'application/pdf',
  png  => 'image/png',
  svg  => 'image/svg+xml',
  txt  => 'text/plain',
  xml  => 'application/xml',
  zip  => 'application/zip',
};

# Dies on wrong arguments, unknown ones first (see Sentry::Internal::Base): they are
# the application's mistake, made where it adds the attachment, not where
# an event is captured
sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  my ($path, $bytes) = $self->@{qw(path bytes)};
  croak "$class: path or bytes required" if !defined $path && !defined $bytes;
  croak "$class: bytes must be a string or a code reference"
    if ref $bytes && ref $bytes ne 'CODE';

  my $filename = $self->{filename} //= defined $path ? basename($path) : undef;
  croak "$class: filename required for bytes" if !defined $filename;
  $self->{content_type}
    //= _CONTENT_TYPES->{ lc(($filename =~ /\.(\w+)\z/)[0] // '') };
  return $self;
}

# An attachment or the arguments of one; dies on anything else
sub from ($class, $attachment) {
  return $class->new($attachment) if ref $attachment eq 'HASH';
  return $attachment if blessed $attachment && $attachment->isa(__PACKAGE__);
  croak "$class: not an attachment or a hash of its arguments: "
    . ($attachment // 'undef');
}

# The envelope item, read now (a file as it is when the event happens);
# undef if it cannot be read or is larger than $max_size bytes
sub to_envelope_item ($self, $max_size) {
  my $bytes = try_catch(
    sub { $self->_read($max_size) },
    sub ($error) {
      chomp $error;
      logger->warn("Not attaching @{[$self->filename]}: $error");
      return undef;
    }
  ) // return undef;

  return Sentry::Envelope::Item->new(
    type    => Sentry::Internal::ItemType::ATTACHMENT,
    payload => $bytes,
    headers => {
      # Spec: telemetry/attachments/#wire-standard-attachment
      filename => base_name($self->filename) // $self->filename,
      map { defined $self->$_ ? ($_ => $self->$_) : () }
        qw(content_type attachment_type)
    },
  );
}

# Bytes: text is sent as UTF-8
sub _read ($self, $max_size) {
  my $bytes = $self->bytes;
  $bytes = $bytes->()                     if ref $bytes eq 'CODE';
  $bytes = _slurp($self->path, $max_size) if !defined $bytes;
  die "no bytes\n"     if !defined $bytes;
  utf8::encode($bytes) if utf8::is_utf8($bytes);
  _check_size(length $bytes, $max_size);
  return $bytes;
}

sub _check_size ($size, $max_size) {
  die "$size bytes, more than $max_size\n" if $size > $max_size;
  return;
}

# A file too large is not read at all
sub _slurp ($path, $max_size) {
  open my $handle, '<:raw', $path or die "reading it failed: $!\n";
  _check_size(-s $handle // 0, $max_size);
  my $bytes = do { local $/ = undef; readline $handle };
  close $handle or die "reading it failed: $!\n";
  return $bytes // die "reading it failed: $!\n";
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Attachment - A file sent along with error events

=head1 SYNOPSIS

  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->add_attachment({ path => '/etc/myapp/config.yml' });
    $scope->add_attachment({
      bytes        => $report,
      filename     => 'report.json',
      content_type => 'application/json',
    });
  });

  # In before_send, the attachments of the event
  before_send => sub ($event, $hint) {
    $hint->{attachments}->@* =
      grep { $_->filename ne 'secret.txt' } $hint->{attachments}->@*;
    return $event;
  },

=head1 DESCRIPTION

An L<attachment|https://develop.sentry.dev/sdk/telemetry/attachments/>:
a file or data sent in the envelope of an event, which Sentry shows with
the event. Attachments are added to a scope (L<Sentry::Scope/"add_attachment">)
and sent with every error, message and feedback event captured while the
scope is in effect, not with spans. Before L<Sentry::SDK/"before_send">,
the attachments of an event are in the hint, C<attachments>: the callback may
remove or add some.

A file is read when an event is sent, so that it shows its content at that
time. An attachment that cannot be read, or is larger than
L<Sentry::SDK/"max_attachment_size">, is left out with a warning; the event is
sent without it. Attachments count against the C<attachment> quota of the
Sentry project and are rate limited by it.

=head1 ATTRIBUTES

=head2 path

The file to send.

=head2 bytes

The data to send instead of a file: a string or a code reference returning
one, called when an event is sent. Text (a string of characters) is sent
UTF-8 encoded.

=head2 filename

The name Sentry shows; default the file name of L</path>. Required with
L</bytes>. Sent without directories, as the protocol wants a file name.

=head2 content_type

The media type, e.g. C<text/plain>; default by the extension of the file
name for common types, else none (Sentry assumes
C<application/octet-stream>).

=head2 attachment_type

The kind of attachment Sentry processes it as, default C<event.attachment>
(a plain file). See the
L<attachment types|https://develop.sentry.dev/sdk/telemetry/attachments/>.

=head1 METHODS

=head2 new

  my $attachment = Sentry::Attachment->new(path => $path);
  my $attachment = Sentry::Attachment->new(
    bytes => $data, filename => 'data.bin');

Takes the attributes. Dies without C<path> or C<bytes>, without
C<filename> for C<bytes>, and on unknown arguments.

=head1 INTERNAL METHODS

=head2 from

An attachment, or one made of a hash reference of arguments.

=head2 to_envelope_item

  my $item = $attachment->to_envelope_item($max_size);

The envelope item, or C<undef> if the attachment cannot be read or is
larger than C<$max_size> bytes.

=head1 SEE ALSO

L<Sentry::Scope/"add_attachment">

=cut
