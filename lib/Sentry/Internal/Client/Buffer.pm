package Sentry::Internal::Client::Buffer;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type    qw(POSITIVE_INTEGER POSITIVE_NUMBER);
use Sentry::Internal::Clock   ();
use Sentry::Internal::Process ();

# What a client sends in batches instead of one by one: a buffer is due
# once it holds max_items, or with the next item once the oldest has
# waited interval seconds (of the monotonic clock: setting the system's
# time must not hold a batch back or send it early). Perl has no flusher
# thread: event loop integrations send what is due while they wait (see
# send_due of the client core), the client sends the rest when it is flushed
# and at exit, and at the end of a request what must not wait for the next
# one. Subclasses hold the content: keep($item),
# envelope_items and forget.

# undef: no limit
has max_items            => (isa      => POSITIVE_INTEGER);
has interval             => (required => 1, isa => POSITIVE_NUMBER);
has sends_at_request_end => (default  => !!1);

has _count  => (is => 'rw', default => 0);
has _oldest => (is => 'rw');                 # when the first item came
has _owner  => (is => 'rw', default => sub { Sentry::Internal::Process->id });

# Returns whether the buffer should be sent now
sub add ($self, $item, $now = Sentry::Internal::Clock::monotonic()) {
  $self->forget_parent;
  $self->keep($item);
  $self->_count($self->_count + 1);
  $self->_oldest($now) if !defined $self->_oldest;
  return $self->is_due($now);
}

sub is_due ($self, $now = Sentry::Internal::Clock::monotonic()) {
  $self->forget_parent;
  my $oldest = $self->_oldest // return !!0;
  my $max    = $self->max_items;
  return !!((defined $max && $self->_count >= $max)
    || $now - $oldest >= $self->interval);
}

# The envelope items of what was collected; the buffer is empty
# afterwards, so that what is captured while they are sent goes into the
# next batch
sub take_items ($self) {
  $self->forget_parent;
  return () if !$self->_count;
  my @items = $self->envelope_items;
  $self->clear;
  return @items;
}

# What to send: { items => [...] } of envelopes without trace header, or
# with { trace => $dynamic_sampling_context } (see Sentry::Internal::Client::Buffer::Spans).
# %args: all (also what is not due yet, e.g. at a flush).
sub take_batches ($self, %args) {
  my @items = $self->take_items or return ();
  return ({ items => \@items });
}

# Whether $item goes to $sender (a Sentry::Internal::Client::Sender) as
# soon as it comes, as its transport batches it itself
sub hands_over_at_once ($self, $sender, $item) {
  return !!0;
}

# The content, kept by subclasses
sub keep           ($self, $item) { die ref($self) . " does not keep items\n" }
sub envelope_items ($self) { die ref($self) . " has no envelope items\n" }
sub forget         ($self) { die ref($self) . " cannot forget\n" }

# A forked child starts empty: its parent sends what it collected. Before
# what is kept is read or changed, also by subclasses.
sub forget_parent ($self) {
  return if Sentry::Internal::Process->owns($self->_owner);
  $self->_owner(Sentry::Internal::Process->id);
  $self->clear;
  return;
}

sub clear ($self) {
  $self->_count(0)->_oldest(undef);
  $self->forget;
  return;
}

# Of subclasses that took or dropped items themselves: the number left
sub set_item_count ($self, $count) {
  $self->_count($count);
  $self->_oldest(undef) if !$count;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Buffer - Internal: items waiting to be sent in a batch

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The base
of what a client collects until it is due: logs and metrics
(L<Sentry::Internal::Client::Buffer::Batch>, see L<Sentry::SDK/LOGS>), ended
sessions (L<Sentry::Internal::Client::Buffer::Sessions>, see
L<Sentry::SDK/"RELEASE HEALTH">) and spans
(L<Sentry::Internal::Client::Buffer::Spans>). C<add> returns whether the buffer is
due, C<take_items> empties it into envelope items, C<take_batches> into
what goes into one envelope each, C<clear> empties it. Subclasses
implement C<keep($item)>, C<envelope_items> and C<forget>. For their own
methods: C<forget_parent> empties the buffer of a forked child, which
starts empty, and C<set_item_count($count)> sets the number of items
left once they took or dropped some themselves.

=cut
