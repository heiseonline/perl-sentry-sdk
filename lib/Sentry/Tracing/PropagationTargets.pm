package Sentry::Tracing::PropagationTargets;
use Mojo::Base -strict, -signatures;

use List::Util qw(any);
use Mojo::URL;

use constant _HTTP_PORT  => 80;
use constant _HTTPS_PORT => 443;

# Whether $url matches one of the trace_propagation_targets (all URLs
# without targets). A string is a host or a URL prefix: as substring,
# "api.example.com" would also match "https://evil.example/?api.example.com"
# and hand out the trace.
sub matches ($package, $targets, $url) {
  return 1 unless $targets;

  my $parsed = Mojo::URL->new($url);
  return
    any { ref $_ eq 'Regexp' ? $url =~ $_ : _matches_target($parsed, $_) }
    $targets->@*;
}

# A prefix is compared by parts: as text, "https://api.example.com" would
# also be a prefix of "https://api.example.com.evil.example/" and of
# "https://api.example.com@evil.example/"
sub _matches_target ($url, $target) {
  my $host = lc($url->host // '');
  return lc $target eq $host if $target !~ m{://};

  my $prefix = Mojo::URL->new($target);
  return 0
    if $url->protocol ne $prefix->protocol
    || $host ne lc($prefix->host // '')
    || _port($url) ne _port($prefix);

  my $path = $prefix->path->to_string;
  return 1 if $path eq '' || $path eq '/';

  my $url_path = $url->path->to_string;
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
