package Sentry::SourceFileRegistry;
use Mojo::Base -base, -signatures;

use Encode     qw(decode);
use Mojo::File ();
use Sentry::Cache;
use Sentry::SourceFileRegistry::ContextLine;
use Try::Tiny qw(catch try);

has _cache => sub { Sentry::Cache->get_instance };

sub _get_cached_context_line ($self, $file) {
  if (!$self->_cache->exists($file)) {
    my $context = Sentry::SourceFileRegistry::ContextLine->new(
      content => _read_source($file));

    $self->_cache->set($file, $context);
  }

  return $self->_cache->get($file);
}

# Undecoded, the JSON encoder would encode UTF-8 sources twice. Legacy
# (e.g. Latin-1) bytes become U+FFFD.
sub _read_source ($file) {
  return undef if !-f $file || !-r _;

  return try {
    decode('UTF-8', Mojo::File->new($file)->slurp, Encode::FB_DEFAULT);
  } catch {
    undef
  };
}

sub get_context_lines ($self, $file, $line) {
  return $self->_get_cached_context_line($file)->get($line);
}

1;
