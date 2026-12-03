package Sentry::Integration::MIMELite;
use Sentry::Base 'Sentry::Integration::Base';

use Sentry::Scope ();

# Its wrappers sit between the application and MIME::Lite: croak reports
# the application's line, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.mail.mime_lite'}

# What send() dispatches to, by the name of the transport
use constant _TRANSPORTS => qw(sendmail smtp smtp_simple sub testfile);

sub install ($self) {
  for my $transport (_TRANSPORTS) {
    $self->patch(
      'MIME::Lite',
      'MIME::Lite',
      "send_by_$transport",
      sub ($integration, $orig, $message, @args) {
        return $integration->_send($transport,
          sub { $orig->($message, @args) });
      }
    );
  }
  return;
}

sub _send ($self, $transport, $send) {
  my $in_span = sub ($scope = undef) {
    return $self->in_span(
      { op => 'mail.send', description => $transport },
      sub ($span) {

        # The SMTP commands of the transport are children
        $scope->set_span($span) if $scope && $span;
        return $send->();
      },
      sub ($span, $error, $sent = undef, @) {
        my $ok = !defined $error && $sent;
        $span->status($ok ? 'ok' : 'internal_error') if $span;
        $self->add_breadcrumb({
          category => 'mail',
          message  => "sent by $transport",
          $ok ? () : (level => 'error'),
        })
          if $self->breadcrumbs;
      }
    );
  };

  return $self->tracing && Sentry::Scope->get_active_span
    ? Sentry::Scope->with_scope($in_span)
    : $in_span->();
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MIMELite - Spans and breadcrumbs for MIME::Lite

=head1 DESCRIPTION

Enabled by default. Records every message sent with L<MIME::Lite>
(C<< $message->send >>, whichever transport: C<sendmail>, C<smtp>,
C<smtp_simple>, C<sub>, C<testfile>) as span with op C<mail.send>, named
after the transport, and breadcrumb with category C<mail>. Sentry defines
no op for sending mail. With C<smtp>, the commands of L<Net::SMTP> are
child spans (see L<Sentry::Integration::NetSMTP>).

Neither the message (subject, body) nor its addresses nor the transport's
arguments (hosts, credentials) are recorded. A message that could not be
sent (the transport returned false or died) gives the span the status
C<internal_error> and the breadcrumb the level C<error>; return values and
exceptions are unchanged.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.mail.mime_lite> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
