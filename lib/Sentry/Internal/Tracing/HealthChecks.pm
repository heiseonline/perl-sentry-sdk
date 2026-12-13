package Sentry::Internal::Tracing::HealthChecks;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(is_health_check);

# What Sentry's inbound filter "Filter out health check transactions"
# drops (HEALTH_CHECK_GLOBS of Sentry, which Relay matches against whole
# transaction names, ignoring case), and dynamic sampling deprioritizes:
# https://develop.sentry.dev/application-architecture/dynamic-sampling/biases/#deprioritize-health-checks
# Kept as Sentry writes them, to be compared with its list.
use constant GLOBS => (
  '*healthcheck*',
  '*health-check*',
  '*heartbeat*',
  '*/health{/,}',
  '*/healthy{/,}',
  '*/healthz{/,}',
  '*/health_check{/,}',
  '*/_health{/,}',
  '*/\[_health\]{/,}',
  '*/live{/,}',
  '*/livez{/,}',
  '*/ready{/,}',
  '*/readyz{/,}',
  '*/ping{/,}',
  '*/up{/,}',
  '*/actuator/health{/*,}',
  '*/manage/health{/*,}',
);

my $Pattern = do {
  my $any = join '|', map { _regex($_) } GLOBS;
  qr/\A(?:$any)\z/si;
};

sub is_health_check($name) {
  return !!(defined $name && $name =~ $Pattern);
}

# Relay's glob syntax as far as the list uses it: * for any characters,
# {a,b} for alternatives, \ for the character after it
sub _regex($glob) {
  my ($regex, $depth) = ('', 0);
  for my $token ($glob =~ /\\.|./gs) {
    $regex .=
      $token eq '*'
        ? '.*'
        : $token eq '{'
          ? do {
            $depth++;
            '(?:';
          }
          : $token eq '}' && $depth
            ? do {
              $depth--;
              ')';
            }
            : $token eq ',' && $depth
              ? '|'
              : length $token == 2
                ? quotemeta substr $token, 1
                : quotemeta $token;
  }
  return $regex;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::HealthChecks - Internal: names of health check requests

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<is_health_check($name)> tells whether a root span of that name is a
health check by the patterns of Sentry's inbound filter for them (see
L<Sentry::SDK/trace_health_checks>).

=cut
