package Sentry::Integration::NetSMTP;
use Sentry::Internal::Base 'Sentry::Internal::Integration::NetCmd';

sub origin   ($self) {'auto.smtp.net_smtp'}
sub protocol ($self) {'smtp'}

sub install ($self) {
  $self->record_client(
    'Net::SMTP',
    {
      # Each a round trip to the server. AUTH's arguments are credentials,
      # DATA's the message: neither is recorded.
      (map { ($_ => {}) } qw(auth data hello quit reset starttls)),
      (
        map { ($_ => { describe => \&_describe_sender }) }
          qw(mail send send_and_mail send_or_mail)
      ),

      # to, cc and bcc are aliases of the original recipient
      (
        map { ($_ => { describe => \&_describe_recipients }) }
          qw(bcc cc recipient to)
      ),

      # The server accepted (or refused) the message
      dataend => { breadcrumb => !!1 },
    }
  );
  return;
}

# Addresses identify people: only with send_default_pii
sub _describe_sender ($instrumentation, $name, $smtp, $address = undef, @) {
  return _with_addresses($instrumentation, $name, $address);
}

sub _describe_recipients ($instrumentation, $name, $smtp, @addresses) {
  pop @addresses if @addresses && ref $addresses[-1];    # options
  return _with_addresses($instrumentation, $name, @addresses);
}

sub _with_addresses ($instrumentation, $name, @addresses) {
  my @shown = grep { defined && !ref } @addresses;
  return $name
    if !@shown || !$instrumentation->context->options->send_default_pii;
  return join ' ', $name, @shown;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::NetSMTP - Spans and breadcrumbs for Net::SMTP

=head1 DESCRIPTION

Enabled by default. Records connecting with L<Net::SMTP> (C<new>, which
includes the greeting and C<hello>) and the methods C<hello>, C<auth>,
C<starttls>, C<mail> (and C<send>, C<send_or_mail>, C<send_and_mail>),
C<recipient> (and C<to>, C<cc>, C<bcc>), C<data>, C<dataend>, C<reset> and
C<quit> as spans with op C<smtp.client>, named after the method, with the
attributes C<server.address> (the host as given to C<new>) and C<server.port>. Sentry
defines no op for SMTP; this follows C<http.client>. Connecting and the end
of each message (C<dataend>, also called by C<data> with the message) get
a breadcrumb with category C<smtp>.

Neither the message nor credentials are recorded. Sender and recipient
addresses are part of the span's name only with
L<Sentry::SDK/"send_default_pii">.

A method that fails (the server answered with an error code, e.g. a
rejected recipient) gives the span the status C<error> and the
breadcrumb the level C<error>; return values and exceptions are unchanged.
Mail sent by modules built on Net::SMTP (e.g. L<MIME::Lite>) is recorded
as well.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 protocol

C<smtp>, see C<Sentry::Internal::Integration::NetCmd>.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.smtp.net_smtp> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
