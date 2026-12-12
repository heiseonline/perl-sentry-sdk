package Sentry::Instrumentation::Web::CGIHeader;
use Sentry::Internal::Base -base;

use Sentry::Internal::HttpStatus qw(FOUND OK);

# Servers running CGI or FastCGI applications do not tell them the HTTP
# status of their response: it is in the CGI header the application prints,
# e.g. a Status header of its own

has ended       => (is => 'rw', default => !!0);    # its end was printed
has http_status => (is => 'rw');                    # once complete

has _header   => (is => 'rw', default => '');
has _complete => (is => 'rw', default => !!0);

# Beyond that, the output is no CGI header this understands
use constant _MAX_HEADER => 8_192;

# Of non-parsed headers, and the Status header
use constant _STATUS_LINES =>
  (qr{\AHTTP/\d(?:\.\d)?[ \t]+(\d{3})\b}, qr/^Status:[ \t]*(\d{3})\b/mi);

# Returns whether the header is complete: its end was printed, or what was
# printed is no header
sub add_output ($self, $output) {
  return !!1 if $self->_complete;

  my $header = $self->{_header} .= $output;
  if ($header =~ /\A(.*?)\r?\n\r?\n/s) {
    $self->ended(!!1)->http_status(_http_status($1));
  } elsif (length $header <= _MAX_HEADER) {
    return !!0;
  }
  $self->_complete(!!1)->_header('');
  return !!1;
}

# As CGI defines it: Status, or a redirect to another site, or 200. A
# Location of the same site is a redirect inside the server (Apache), or a
# 302 (nginx): unknown. Non-parsed headers start with the status line.
sub _http_status ($header) {
  for my $status_line (_STATUS_LINES) {
    my ($status) = $header =~ $status_line;
    return $status if defined $status;
  }
  return FOUND if $header =~ m{^Location:[ \t]*[a-z][a-z0-9+.-]*://}mi;
  return $header =~ /^Location:/mi ? undef : OK;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::CGIHeader - The HTTP status of a CGI header

=head1 DESCRIPTION

Reads the CGI header a CGI or FastCGI application prints for the
HTTP status of its response: its C<Status> header or non-parsed status
line, 302 for a C<Location> of another site, else 200; none for a
C<Location> of the same site, which depends on the server.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 ATTRIBUTES

=head2 ended

Whether the end of the header was printed.

=head2 http_status

The HTTP status, once the header is complete.

=head1 METHODS

=head2 add_output

  my $complete = $header->add_output($printed);

Reads what the application printed; true once the header is complete.

=cut
