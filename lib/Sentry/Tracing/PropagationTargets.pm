package Sentry::Tracing::PropagationTargets;
use Sentry::Base -base;

use List::Util  qw(any);
use Sentry::URL ();

use constant _HTTP_PORT  => 80;
use constant _HTTPS_PORT => 443;

# The trace_propagation_targets: strings and regexes, undef for all URLs
has 'targets';

# Parsed once: matches runs for every outgoing request. A string is a host
# or a URL prefix: as substring, "api.example.com" would also match
# "https://evil.example/?api.example.com" and hand out the trace.
has _matchers => sub ($self) {
  my $targets = $self->targets or return undef;
  return [
    map { ref $_ eq 'Regexp' ? $_ : m{://} ? Sentry::URL->parse($_) : lc }
      $targets->@*
  ];
};

sub matches ($self, $url) {
  my $matchers = $self->_matchers // return 1;
  my $parsed   = Sentry::URL->parse($url);
  return any {
        ref $_ eq 'Regexp' ? $url =~ $_
      : ref $_             ? _has_prefix($parsed, $_)
      : $_ eq lc($parsed->host // '')
  } $matchers->@*;
}

# A prefix is compared by parts: as text, "https://api.example.com" would
# also be a prefix of "https://api.example.com.evil.example/" and of
# "https://api.example.com@evil.example/"
sub _has_prefix ($url, $prefix) {
  return 0
    if $url->protocol ne $prefix->protocol
    || lc($url->host // '') ne lc($prefix->host // '')
    || _port($url) ne _port($prefix);

  my $path = $prefix->path;
  return 1 if $path eq '' || $path eq '/';

  my $url_path = $url->path;
  return 0 if index($url_path, $path) != 0;
  return
       $path =~ m{/\z}
    || length $url_path == length $path
    || substr($url_path, length $path, 1) eq '/';
}

sub _port ($url) {
  return $url->port // ($url->protocol eq 'https' ? _HTTPS_PORT : _HTTP_PORT);
}

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::PropagationTargets - Matches URLs against trace_propagation_targets

=head1 DESCRIPTION

Internal. See L<Sentry::SDK/"trace_propagation_targets">.

=cut
