package Sentry::Client::Buffer;
use Sentry::Base -base;

use Time::HiRes;

# Logs and the like are sent in batches, like sentry-python's batchers:
# once flush_size are collected, or with the next one once the oldest has
# waited interval seconds. Perl has no flusher thread; the client sends the
# rest when it is flushed, when a request ends and at exit.

has item_type  => sub { die 'item_type is required' };
has flush_size => 100;
has interval   => 5;

has _items  => sub { [] };
has _oldest => undef;        # when the first of _items came
has _pid    => sub {$$};

# A forked child starts empty: its parent sends what it collected
sub _detect_fork ($self) {
  return if $self->_pid == $$;
  $self->_pid($$)->_items([])->_oldest(undef);
  return;
}

# Returns whether the buffer should be sent now
sub add ($self, $item, $now = Time::HiRes::time) {
  $self->_detect_fork;
  push $self->_items->@*, $item;
  $self->_oldest($now) if !defined $self->_oldest;
  return $self->_items->@* >= $self->flush_size
    || $now - $self->_oldest >= $self->interval;
}

# The items collected, oldest first; the buffer is empty afterwards, so
# that what is captured while they are sent goes into the next batch
sub take ($self) {
  $self->_detect_fork;
  my $items = $self->_items;
  $self->_items([])->_oldest(undef);
  return $items->@*;
}

1;

=encoding utf8

=head1 NAME

Sentry::Client::Buffer - Internal: items waiting to be sent in a batch

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Collects
the items of one type (e.g. logs) of a client until a batch is due, see
L<Sentry::SDK/LOGS>.

=cut
