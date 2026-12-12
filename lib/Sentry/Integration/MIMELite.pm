package Sentry::Integration::MIMELite;
use Sentry::Internal::Base 'Sentry::Integration::Base';

# Its wrappers sit between the application and MIME::Lite: croak reports
# the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

use Sentry::Internal::SpanStatus ();
use Sentry::Severity             ();

sub origin ($self) {'auto.mail.mime_lite'}

# What send() dispatches to, by the name of the transport
use constant _TRANSPORTS => qw(sendmail smtp smtp_simple sub testfile);

sub install ($self) {
  for my $transport (_TRANSPORTS) {
    $self->patch(
      'MIME::Lite',
      'MIME::Lite',
      "send_by_$transport",
      sub ($integration, $context, $orig, $message, @args) {
        return $integration->_send($integration->instrumentation($context),
          $transport, sub { $orig->($message, @args) });
      }
    );
  }
  return;
}

sub _send ($self, $instrumentation, $transport, $send) {
  # The SMTP commands of the transport are children
  return $instrumentation->in_active_span(
    { op => 'mail.send', description => $transport },
    sub ($) { $send->() },
    sub ($span, $error, $sent = undef, @) {
      my $ok = !defined $error && $sent;
      $span->set_status(Sentry::Internal::SpanStatus->from_failed(!$ok))
        if $span;
      $instrumentation->add_breadcrumb({
        category => 'mail',
        message  => "sent by $transport",
        $ok ? () : (level => Sentry::Severity::ERROR),
      })
        if $self->breadcrumbs;
    }
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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
C<error> and the breadcrumb the level C<error>; return values and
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
