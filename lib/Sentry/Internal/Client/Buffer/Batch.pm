package Sentry::Internal::Client::Buffer::Batch;
use Sentry::Internal::Base 'Sentry::Internal::Client::Buffer';

use Sentry::Envelope::Item ();
use Sentry::Internal::Type qw(POSITIVE_INTEGER);

has item_type => (required => 1);

# An envelope carries only so many logs or metric values
has max_items => (required => 1,    isa     => POSITIVE_INTEGER);
has _items    => (is       => 'rw', default => sub { [] });

sub keep ($self, $item) {
  push $self->_items->@*, $item;
  return;
}

sub envelope_items ($self) {
  return Sentry::Envelope::Item->for_batch($self->item_type, $self->_items);
}

sub forget ($self) {
  $self->_items([]);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Buffer::Batch - Internal: logs or metric values waiting to be sent

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Internal::Client::Buffer> sending what it collected as one batch item of
its C<item_type> (C<log>, C<trace_metric>).

=cut
