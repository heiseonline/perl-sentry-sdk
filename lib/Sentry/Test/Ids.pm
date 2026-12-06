package Sentry::Test::Ids;
use Sentry::Internal::Base;

use Carp                          qw(croak);
use Sentry::Internal::Id          ();
use Sentry::Internal::Id::CheckIn ();
use Sentry::Internal::Id::Event   ();
use Sentry::Internal::Id::Session ();
use Sentry::Internal::Id::Span    ();
use Sentry::Internal::Id::Trace   ();

# The ids the SDK makes; an unknown kind would count on its own
use constant _ID_CLASSES => (
  Sentry::Internal::Id::Event::,   Sentry::Internal::Id::CheckIn::,
  Sentry::Internal::Id::Session::, Sentry::Internal::Id::Trace::,
  Sentry::Internal::Id::Span::,
);
use constant _MAX => 2**32 - 1;

sub sequential ($class) {

  # Freed at once, the ids would be random again before the test ran
  croak 'Keep the object sequential returns: freed, ids are random again'
    if !defined wantarray;
  croak 'Ids are sequential already' if Sentry::Internal::Id::source();

  my $self = bless { counts => {} }, $class;
  Sentry::Internal::Id::use_source($self);
  return $self;
}

# Called by Sentry::Internal::Id for each id: the next number of its kind
sub id_bytes ($self, $kind, $length) {
  state $known = { map { ($_->KIND => 1) } _ID_CLASSES };
  croak "Unknown kind of id: $kind" if !$known->{$kind};
  my $n = ++$self->{counts}{$kind};
  croak "More than @{[ _MAX ]} ids of kind $kind" if $n > _MAX;
  return _bytes($n, $length);
}

sub restore ($self) {
  Sentry::Internal::Id::use_source(undef) if $self->is_active;
  return;
}

sub is_active ($self) {
  my $source = Sentry::Internal::Id::source();
  return !!($source && $source == $self);
}

# The ids the SDK makes while sequential, to compare with
sub event_id ($class, $n) {
  return _id(Sentry::Internal::Id::Event::, $n)->to_string;
}

sub check_in_id ($class, $n) {
  return _id(Sentry::Internal::Id::CheckIn::, $n)->to_string;
}

sub session_id ($class, $n) {
  return _id(Sentry::Internal::Id::Session::, $n)->to_uuid;
}

sub trace_id ($class, $n) {
  return _id(Sentry::Internal::Id::Trace::, $n)->to_string;
}

sub span_id ($class, $n) {
  return _id(Sentry::Internal::Id::Span::, $n)->to_string;
}

sub _id ($id_class, $n) {
  return $id_class->from_bytes(_bytes(_number($n), $id_class->BYTES));
}

# $n big-endian in the last bytes: readable, and clear of the version bits
# of UUIDs
sub _bytes ($n, $length) {
  return substr(("\0" x $length) . pack('N', $n), -$length);
}

sub _number ($n) {
  croak "Ids count from 1, not '@{[ $n // 'undef' ]}'"
    if !defined $n || $n !~ /\A[1-9][0-9]*\z/ || $n > _MAX;
  return $n;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Test::Ids - Makes the SDK's ids reproducible in tests

=head1 SYNOPSIS

  use Sentry::Test;
  use Sentry::Test::Ids;

  my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  my $ids    = Sentry::Test::Ids->sequential;

  Sentry::SDK->capture_message('hello');

  is $sentry->last_event->{event_id}, Sentry::Test::Ids->event_id(1);
  # 00000000000040008000000000000001

=head1 DESCRIPTION

Ids are random, so tests usually leave them out of what they compare.
While sequential, each kind of id counts from 1 instead: event ids, the
ids of check-ins and sessions, trace ids and span ids, each on its own.
The first event of a test has the event id 1, whatever traces or sessions
were started before it.

Event, check-in and session ids stay valid UUIDs (version 4), with the
number in their last digits; trace ids and span ids are the number in hex,
padded with zeros. The class methods below make the ids to compare with.

Processes forked while ids are sequential count on from where their
parent was, each on its own: their ids repeat. Ids are sequential for the
whole process until the object
L</sequential> returned is freed, at the latest at the end of the test,
or with L</restore>.

=head1 METHODS

=head2 sequential

  my $ids = Sentry::Test::Ids->sequential;

Makes the SDK's ids count from 1 per kind, until the object is freed or
L</restore>d. Dies if ids are sequential already, and in void context: the
object would be freed at once.

=head2 restore

  $ids->restore;

Makes the SDK's ids random again.

=head2 is_active

Whether ids are still made by this object.

=head2 event_id

  Sentry::Test::Ids->event_id(1);    # 00000000000040008000000000000001

The id of the event with the given number, counted from 1.

=head2 check_in_id

  Sentry::Test::Ids->check_in_id(1);

The id of the check-in with the given number, e.g. the first
L<Sentry::SDK/"monitor"> of the test.

=head2 session_id

  Sentry::Test::Ids->session_id(1);  # 00000000-0000-4000-8000-000000000001

The id (C<sid>) of the session with the given number.

=head2 trace_id

  Sentry::Test::Ids->trace_id(1);    # 00000000000000000000000000000001

=head2 span_id

  Sentry::Test::Ids->span_id(2);     # 0000000000000002

Span ids count the spans and the traces (each scope's trace has a span id
of its own), in the order they were made.

=head2 id_bytes

Internal: the bytes of the next id of a kind, for C<Sentry::Internal::Id>.

=head1 SEE ALSO

L<Sentry::Test>, L<Sentry::Test::Clock>

=cut
