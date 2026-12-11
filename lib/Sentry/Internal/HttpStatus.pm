package Sentry::Internal::HttpStatus;
use Sentry::Internal::Base;

use Exporter qw(import);

use constant {
  OK                    => 200,
  FOUND                 => 302,
  NOT_FOUND             => 404,
  CONTENT_TOO_LARGE     => 413,
  TOO_MANY_REQUESTS     => 429,
  INTERNAL_SERVER_ERROR => 500,

  # Bounds of the classes, see RFC 9110, section 15
  FIRST_SUCCESS      => 200,
  FIRST_REDIRECTION  => 300,
  FIRST_CLIENT_ERROR => 400,
  FIRST_SERVER_ERROR => 500,

  # Made up by HTTP clients for requests without response: HTTP::Tiny's
  # and AnyEvent::HTTP's 599, AnyEvent::HTTP's 598 for a request the caller
  # cancelled, and its range of them
  CLIENT_FAILED    => 599,
  CLIENT_CANCELLED => 598,
  CLIENT_STATUS    => qr/\A59[0-9]\z/,
};

our @EXPORT_OK = qw(
  OK FOUND NOT_FOUND CONTENT_TOO_LARGE TOO_MANY_REQUESTS
  INTERNAL_SERVER_ERROR
  FIRST_SUCCESS FIRST_REDIRECTION FIRST_CLIENT_ERROR FIRST_SERVER_ERROR
  CLIENT_FAILED CLIENT_CANCELLED CLIENT_STATUS
);

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::HttpStatus - Internal: the HTTP status codes the SDK
knows by name

=head1 SYNOPSIS

  use Sentry::Internal::HttpStatus qw(FIRST_SERVER_ERROR);

  my $failed = $status >= FIRST_SERVER_ERROR;

=cut
