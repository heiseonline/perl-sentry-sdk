package Sentry::Internal::SpanStatus;
use Sentry::Internal::Base 'Sentry::Internal::Enum';

use Sentry::Internal::HttpStatus qw(FIRST_CLIENT_ERROR);

use constant {
  OK    => __PACKAGE__->instance('ok'),
  ERROR => __PACKAGE__->instance('error'),
};

sub from_failed ($class, $failed) {
  return $failed ? ERROR : OK;
}

# 4xx and 5xx responses are errors
# Spec: foundations/client/integrations/http-client/#performance-spans
sub from_http ($class, $http_status) {
  return $class->from_failed($http_status >= FIRST_CLIENT_ERROR);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::SpanStatus - Internal: the statuses of spans

=head1 SYNOPSIS

  $span->set_status(Sentry::Internal::SpanStatus::ERROR);
  $span->set_status(Sentry::Internal::SpanStatus->from_failed($failed));
  $span->set_status(Sentry::Internal::SpanStatus->from_http(404));    # error

=cut
