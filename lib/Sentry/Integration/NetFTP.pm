package Sentry::Integration::NetFTP;
use Sentry::Internal::Base 'Sentry::Internal::Integration::NetCmd';

use File::Basename qw(basename);

sub origin   ($self) {'auto.file.net_ftp'}
sub protocol ($self) {'ftp'}

# https://develop.sentry.dev/sdk/telemetry/traces/span-operations/: the
# category of operations on file systems, internal or external
sub op ($self) {'file.ftp'}

# Methods taking a remote path first
use constant _PATH_METHODS => qw(
  cwd delete dir get ls mdtm mkdir rename rmdir size
);

# Methods storing a local file under a remote name, by default its own
use constant _STORE_METHODS => qw(append put put_unique);

sub install ($self) {
  $self->record_client(
    'Net::FTP',
    {
      (
        map { ($_ => { describe => \&_describe_path, breadcrumb => !!1 }) }
          _PATH_METHODS
      ),
      (
        map { ($_ => { describe => \&_describe_store, breadcrumb => !!1 }) }
          _STORE_METHODS
      ),

      # Never the credentials, nor the user
      (map { ($_ => { breadcrumb => !!1 }) } qw(cdup login quit)),
    }
  );
  return;
}

sub _describe_path ($instrumentation, $name, $ftp, $path = undef, @) {
  return _described($instrumentation, $name, $path);
}

sub _describe_store (
  $instrumentation, $name, $ftp,
  $local  = undef,
  $remote = undef, @
) {
  $remote //= basename($local) if defined $local && !ref $local;
  return _described($instrumentation, $name, $remote);
}

# Paths may hold ids and tokens, which become "*" without send_default_pii,
# as in cache keys
sub _described ($instrumentation, $name, $path) {
  return join ' ', $name,
    defined $path ? $instrumentation->scrubber->key($path) : ();
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::NetFTP - Spans and breadcrumbs for Net::FTP

=head1 DESCRIPTION

Enabled by default. Records connecting with L<Net::FTP> (C<new>, which
includes the server's greeting) and the methods C<login>, C<cwd>, C<cdup>,
C<ls>, C<dir>, C<get>, C<put>, C<put_unique>, C<append>, C<delete>,
C<rename>, C<mkdir>, C<rmdir>, C<size>, C<mdtm> and C<quit> as spans with
op C<file.ftp> and breadcrumbs with category C<ftp>, named after the
method and the remote path (e.g. C<get /pub/report.csv>), with the
attributes C<server.address> (the host as given to C<new>) and C<server.port>. FTP
is an operation on a file system (op category C<file>). A transfer's span
covers the whole transfer.

Credentials and the user name are never recorded. Without
L<Sentry::SDK/"send_default_pii">, parts of paths that look like ids or
tokens are replaced by C<*>, as in cache keys.

A method that fails (the server answered with an error code, or C<new>
could not connect) gives the span the status C<error> and the
breadcrumb the level C<error>; return values and exceptions are unchanged.
Methods built on others (e.g. C<rmdir> with C<$recurse>) get child spans
for them.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 protocol

C<ftp>, see C<Sentry::Internal::Integration::NetCmd>.

=head2 op

C<file.ftp>, see C<Sentry::Internal::Integration::NetCmd>.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.file.net_ftp> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
