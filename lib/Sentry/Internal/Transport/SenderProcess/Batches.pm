package Sentry::Internal::Transport::SenderProcess::Batches;
use Sentry::Internal::Base -base;

use List::Util              qw(min);
use Sentry::Envelope        ();
use Sentry::Envelope::Item  ();
use Sentry::Internal::Clock ();
use Sentry::Internal::JSON  qw(decode_json);
use Sentry::Internal::Try   qw(try_catch);

# The logs and metrics a worker hands over, batched across its requests
# (https://develop.sentry.dev/sdk/telemetry/logs/#buffering): the worker
# sends what each request captured as it ends, as it cannot wait for more
# in the server's accept. A batch is sent once it holds 100, or once its
# oldest has waited interval seconds, and with the rest at a flush and
# when the process ends.

# The most an envelope may carry, see Sentry::Internal::Client::Scheduler
use constant _MAX_ITEMS => 100;

# The option batch_flush_interval of the worker
has interval => (is => 'rw', required => 1);

# By item type: { items => [[the number of the envelope it came in, the
# item]...], since => when the oldest came (monotonic), headers => the dsn
# and sdk of the envelope it came in }
has _by_type => (is => 'lazy', default => sub { {} });

# Takes the logs and metrics out of $envelope, the worker's envelope
# $number. Returns how many it keeps, and the items it could not read,
# which the rest of the envelope does not share the fate of.
sub take_from ($self, $envelope, $number,
  $now = Sentry::Internal::Clock::monotonic()) {
  my @items   = $envelope->remove_items(\&_is_batched) or return 0;
  my $headers = $envelope->headers;
  my ($kept, @broken) = (0);
  for my $item (@items) {
    my $payload = $item->payload;
    my $read
      = try_catch(
        sub { (ref $payload ? $payload : decode_json($payload))->{items} },
        sub ($) {undef});
    if (ref $read ne 'ARRAY') {
      push @broken, $item;
      next;
    }
    next if !$read->@*;
    my $batch = $self->_by_type->{ $item->type }
      //= { items => [], since => $now };
    push $batch->{items}->@*, map { [$number, $_] } $read->@*;
    $batch->{headers}
      = { map { exists $headers->{$_} ? ($_ => $headers->{$_}) : () }
        qw(dsn sdk) };
    $kept += $read->@*;
  }
  return ($kept, @broken);
}

# When the oldest batch is due (monotonic), undef without any
sub due_at ($self) {
  my @since = map { $_->{since} } values $self->_by_type->%*;
  return @since ? min(@since) + $self->interval : undef;
}

# What of the worker's $envelope the sender process keeps in batches: an
# envelope of its logs and metrics
sub batched_of ($class, $envelope) {
  my $batched = Sentry::Envelope->new(headers => { $envelope->headers->%* });
  $batched->add_item($_) for grep { _is_batched($_) } $envelope->items->@*;
  return $batched;
}

sub _is_batched ($item) {
  my $type = $item->item_type;
  return !!($type && $type->is_batch);
}

# Batches: { envelope => ..., numbers => [the envelope number of each
# item] }. Of 100 items each: the rest waits for more.
sub take_full ($self) {
  my $by_type = $self->_by_type;
  my @batches;
  for my $type (sort keys $by_type->%*) {
    my $batch = $by_type->{$type};
    while ($batch->{items}->@* >= _MAX_ITEMS) {
      push @batches,
        _batch($type, $batch, [splice $batch->{items}->@*, 0, _MAX_ITEMS]);
    }
    delete $by_type->{$type} if !$batch->{items}->@*;
  }
  return @batches;
}

sub take_due ($self, $now = Sentry::Internal::Clock::monotonic()) {
  my $interval = $self->interval;
  return $self->_take(sub ($batch) {
    $batch->{since} + $interval <= $now;
  });
}

sub take_all ($self) {
  return $self->_take(sub ($) { !!1 });
}

sub is_empty ($self) {
  return !$self->_by_type->%*;
}

# The batches $is_due tells, of at most 100 items each
sub _take ($self, $is_due) {
  my $by_type = $self->_by_type;
  my @batches;
  for my $type (sort keys $by_type->%*) {
    my $batch = $by_type->{$type};
    next if !$is_due->($batch);
    delete $by_type->{$type};
    while (my @chunk = splice $batch->{items}->@*, 0, _MAX_ITEMS) {
      push @batches, _batch($type, $batch, \@chunk);
    }
  }
  return @batches;
}

sub _batch ($type, $batch, $numbered) {
  my $envelope = Sentry::Envelope->new(headers => { $batch->{headers}->%* });
  $envelope->add_item(Sentry::Envelope::Item->for_batch(
    $type => [map { $_->[1] } $numbered->@*]
  ));
  return { envelope => $envelope, numbers => [map { $_->[0] } $numbered->@*] };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess::Batches - Internal: the logs and metrics a sender process batches

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::SenderProcess::Main>.
C<take_from($envelope, $number)> takes the log and metric items out of
an envelope of the worker and returns how many it keeps and the items it
could not read; C<take_full>, C<take_due> and C<take_all> return the
batches that are full, that waited C<interval> seconds, or all, each as
its envelope with the number of the worker's envelope of each item;
C<due_at> tells when the next is due.

=cut
