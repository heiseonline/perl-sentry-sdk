package Sentry::SourceFileRegistry;
use Mojo::Base -base, -signatures;

use Encode     qw(decode);
use Mojo::File ();
use Sentry::Cache;
use Sentry::SourceFileRegistry::ContextLine;
use Try::Tiny qw(catch try);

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

has _cache => sub { Sentry::Cache->get_instance };

sub _get_cached_context_line ($self, $file) {
  if (!$self->_cache->exists($file)) {
    my $content = _read_source($file);
    my $context
      = Sentry::SourceFileRegistry::ContextLine->new(content => $content);

    $self->_cache->set($file, $context, length($content // ''));
  }

  return $self->_cache->get($file);
}

# Undecoded, the JSON encoder would encode UTF-8 sources twice. Legacy
# (e.g. Latin-1) bytes become U+FFFD.
sub _read_source ($file) {
  return undef if !_is_source($file);

  return try {
    decode('UTF-8', Mojo::File->new($file)->slurp, Encode::FB_DEFAULT);
  } catch {
    undef
  };
}

# Scripts often have no extension, but a shebang line
sub _is_source ($file) {
  return 0 if !-f $file || !-r _ || -s _ > _MAX_FILE_SIZE;
  return 1 if $file                            =~ _SOURCE_FILE;
  return 0 if Mojo::File->new($file)->basename =~ /\./;

  open my $handle, '<:raw', $file or return 0;
  my $start;
  my $read = read $handle, $start, _MAX_SHEBANG_LENGTH;
  close $handle or return 0;
  return $read && $start =~ /\A#![^\n]*\bperl/ ? 1 : 0;
}

sub get_context_lines ($self, $file, $line) {
  return $self->_get_cached_context_line($file)->get($line);
}

1;
