package Sentry::Internal::SourceFileRegistry;
use Sentry::Internal::Base -base;

use Encode                                            qw(decode);
use Sentry::Internal::Cache                           ();
use Sentry::DataScrubber                              ();
use Sentry::Internal::SourceFileRegistry::ContextLine ();

# Source context is read from files named in stack traces, and those names
# come from the code: `#line 1 "/etc/shadow"` or a die message of a
# template engine could name any file. Only Perl code and templates are
# read, and only up to a size worth sending.
use constant _MAX_FILE_SIZE => 1_000_000;
use constant _SOURCE_FILE => qr{
  \.(?:pm|pl|t|cgi|fcgi|psgi|plx  # Perl
    |ep|mt|tt|tt2|tmpl|tx)\z      # Mojo, Template Toolkit, HTML::Template, Xslate
}xi;
use constant _MAX_SHEBANG_LENGTH => 256;

has _cache => sub { Sentry::Internal::Cache->get_instance };

sub _get_cached_context_line ($self, $file) {
  if (!$self->_cache->exists($file)) {
    my $content = Sentry::DataScrubber->from_current_client->source_code(
      _read_source($file));
    my $context = Sentry::Internal::SourceFileRegistry::ContextLine->new(
      content => $content);

    $self->_cache->set($file, $context, length($content // ''));
  }

  return $self->_cache->get($file);
}

# Undecoded, the JSON encoder would encode UTF-8 sources twice. Legacy
# (e.g. Latin-1) bytes become U+FFFD.
sub _read_source ($file) {
  return undef if !_is_source($file);

  open my $handle, '<:raw', $file or return undef;
  my $content = do { local $/ = undef; readline $handle };
  close $handle or return undef;
  return decode('UTF-8', $content // '', Encode::FB_DEFAULT);
}

# Scripts often have no extension, but a shebang line
sub _is_source ($file) {
  return 0 if !-f $file || !-r _ || -s _ > _MAX_FILE_SIZE;
  return 1 if $file =~ _SOURCE_FILE;
  return 0 if $file =~ m{\.[^/]*\z};

  open my $handle, '<:raw', $file or return 0;
  my $start;
  my $read = read $handle, $start, _MAX_SHEBANG_LENGTH;
  close $handle or return 0;
  return !!$read && $start =~ /\A#![^\n]*\bperl/;
}

sub get_context_lines ($self, $file, $line) {
  return $self->_get_cached_context_line($file)->get($line);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::SourceFileRegistry - Internal: the source lines around a frame of a stack trace

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Reads (and
caches, see L<Sentry::Internal::Cache>) the files named in stack traces for their
context lines, with hard-coded credentials masked (see
L<Sentry::DataScrubber/"source_code">). Only Perl files and templates up to 1 MB are read, as file
names can be set by code. See L<Sentry::SDK/"include_source_context">.

=cut
