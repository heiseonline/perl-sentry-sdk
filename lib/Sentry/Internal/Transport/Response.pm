package Sentry::Internal::Transport::Response;
use Sentry::Internal::Base -base;

use Sentry::Internal::DataScrubber::Filtered qw(FILTERED);
use Sentry::Internal::HttpStatus qw(
  CONTENT_TOO_LARGE FIRST_REDIRECTION FIRST_SUCCESS TOO_MANY_REQUESTS
);

# Where Sentry tells its rate limits, see
# https://develop.sentry.dev/sdk/foundations/transport/rate-limiting/
use constant {
  RATE_LIMITS_HEADER => 'X-Sentry-Rate-Limits',
  RETRY_AFTER_HEADER => 'Retry-After',
};

# What the transport needs to know of a response to an envelope, whatever
# HTTP client sent it. Without status the request failed: error says why,
# transient whether it may be gone a moment later (only the delivery knows
# its client's errors).
has [qw(status error rate_limits retry_after)];
has transient => (default => false);

# The request failed in the SDK or its HTTP client, e.g. without the TLS
# modules: nothing happened on the way to Sentry
has sdk_error => (default => false);

# ... and so will every request, until the configuration is fixed
has misconfigured => (default => false);

# A network error that says nothing about Sentry, so that sending goes on:
# e.g. a timeout in an event loop the application may have blocked
has inconclusive => (default => false);

sub new($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->{error} = _scrub($self->{error}) if defined $self->{error};
  return $self;
}

# Errors of HTTP clients may quote the proxy URL or the auth header, and they
# end up in the log
sub _scrub($error) {
  return (
    $error =~
    s{//[^/\s@]*@}{//${\ FILTERED}@}gr =~
    s{(sentry_secret=)[^,\s]*}{$1${\ FILTERED}}gr
  );
}

sub is_success($self) {
  my $status = $self->status // return false;
  return $status >= FIRST_SUCCESS && $status < FIRST_REDIRECTION;
}

sub is_network_error($self) {
  return !defined $self->status && !$self->sdk_error;
}

sub is_sdk_error($self) {
  return !defined $self->status && !!$self->sdk_error;
}

# Worth sending again (see Sentry::Internal::Transport::Retry)
sub is_transient($self) {
  return $self->is_network_error && !!$self->transient;
}

sub is_too_large($self) {
  return ($self->status // 0) == CONTENT_TOO_LARGE;
}

sub is_rate_limited($self) {
  return ($self->status // 0) == TOO_MANY_REQUESTS;
}

# For log messages
sub description($self) {
  return $self->status // $self->error // 'no response';
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Response - Internal: the response to an envelope

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::Transport::Http> needs to know of a response, whatever HTTP
client sent the request: status, rate limit headers, or the error of a
failed request (without the credentials it may quote) and whether that
failure is transient or one of the SDK itself, such as a refused or reset connection or a timeout,
rather than one that would happen again, such as a certificate that is
not trusted. C<inconclusive> marks a failure the delivery knows to say
nothing about Sentry (see L<Sentry::Internal::Transport::Protocol>).

=cut
