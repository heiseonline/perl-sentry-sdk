package Sentry::Internal::Event::Error;
use Sentry::Internal::Base 'Sentry::Internal::Event';

use List::Util                 qw(any);
use Sentry::Internal::Grouping ();
use Sentry::Internal::ItemType ();
use Sentry::Internal::JSON     qw(true);

# An error or a message: an event item
# (https://develop.sentry.dev/sdk/telemetry/errors/), with the exceptions,
# threads, stack trace and message interfaces

sub fields ($class) {
  return (
    $class->SUPER::fields,
    type       => Sentry::Internal::Event::SCALAR_FIELD,
    message    => Sentry::Internal::Event::SCALAR_FIELD,
    logentry   => Sentry::Internal::Event::HASH_FIELD,
    stacktrace => Sentry::Internal::Event::SCALAR_FIELD,
    exception  => Sentry::Internal::Event::VALUES_FIELD,
    threads    => Sentry::Internal::Event::VALUES_FIELD,
  );
}

has [qw(type message logentry stacktrace exception threads)] => (is => 'ro');

sub item_type ($self) {Sentry::Internal::ItemType::EVENT}

# The exceptions thrown, oldest first: without the synthetic one that only
# carries a stack trace (see with_synthetic_exception)
sub thrown_exceptions ($self) {
  return grep { !_is_synthetic($_) } ($self->exception // [])->@*;
}

sub _is_synthetic ($exception) {
  my $mechanism = $exception->{mechanism};
  return ref $mechanism eq 'HASH' && !!$mechanism->{synthetic};
}

# The last value is the exception captured; those before it are its causes
sub captured_exception ($self) {
  my @thrown = $self->thrown_exceptions;
  return $thrown[-1];
}

# Not handled only if the mechanism says so
sub is_unhandled ($self) {
  return !!any {
    my $mechanism = $_->{mechanism};
    ref $mechanism eq 'HASH'
      && defined $mechanism->{handled}
      && !$mechanism->{handled};
  } $self->thrown_exceptions;
}

# The text of the message: the field message (a string, or the message
# interface of old SDKs), else the log entry
sub message_text ($self) {
  for my $message ($self->message, $self->logentry) {
    return $message if defined $message && !ref $message;
    next            if ref $message ne 'HASH';
    my $text = $message->{formatted} // $message->{message};
    return $text if defined $text && !ref $text;
  }
  return undef;
}

# A message with nothing that carries a stack trace
sub lacks_stacktrace ($self) {
  return
       !$self->exception
    && !$self->threads
    && !defined $self->stacktrace
    && defined $self->message_text;
}

# https://develop.sentry.dev/sdk/telemetry/errors/#capturemessage: with
# attach_stacktrace, a message gets the stack of its capture as synthetic
# exception, which Sentry groups by its frames and titles by the function
# of the top frame
# (https://develop.sentry.dev/sdk/telemetry/errors/#synthetic-exceptions).
# The message stays the message of the event.
sub with_synthetic_exception ($self, $stacktrace) {
  return $self->update(
    exception => [{
      value      => $self->message_text,
      stacktrace => $stacktrace,
      mechanism  => { type => 'generic', handled => true, synthetic => true },
    }]
  );
}

# The source lines of the frames that group the event, as fingerprint,
# unless it has one (see Sentry::Internal::Grouping). Not for events of other types,
# e.g. a transaction given to capture_event.
sub group_by_context_lines ($self) {
  return $self if defined $self->fingerprint || defined $self->type;
  my @lines = Sentry::Internal::Grouping->context_lines($self->to_hash)
    or return $self;
  return $self->update(fingerprint => ['{{ default }}', @lines]);
}

# https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/:
# Relay limits messages, SDKs should not. Their parameters are data of
# the application.
sub normalize ($self, $normalizer) {
  $self->SUPER::normalize($normalizer);
  my $logentry = $self->logentry;
  $self->update(logentry =>
      { $logentry->%*, params => $normalizer->normalize($logentry->{params}) })
    if $logentry && defined $logentry->{params};
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Event::Error - Internal: an error or message on its way through the client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Internal::Event> of the item type C<event>: errors and messages, with
what the steps of L<Sentry::Internal::Client::EventPipeline> ask of their
exceptions (C<thrown_exceptions>, C<captured_exception>,
C<is_unhandled>), the synthetic exception of
L<Sentry::SDK/"attach_stacktrace"> (C<lacks_stacktrace>,
C<with_synthetic_exception>) and the grouping by source lines
(C<group_by_context_lines>).

=cut
