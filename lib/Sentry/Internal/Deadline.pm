package Sentry::Internal::Deadline;
use Sentry::Internal::Base;

use Carp                    qw(croak);
use List::Util              qw(max reduce);
use Sentry::Internal::Clock ();
use Sentry::Internal::Value qw(is_finite_number);

# When the SDK must be done waiting, e.g. for Sentry when flushing or at
# exit. By the system's monotonic clock: a deadline taken as epoch seconds
# would come early or never if the time is set meanwhile, and one that a
# test's frozen clock stopped would make the application wait for good.
# Immutable; undef stands for no deadline where one is optional.

sub after ($class, $seconds) {
  return
    bless({ at => Sentry::Internal::Clock::system_monotonic() }, $class)
    ->extended_by($seconds);
}

# The deadline $seconds after this one
sub extended_by ($self, $seconds) {
  croak
    "A deadline needs seconds of at least 0, not '@{[ $seconds // 'undef' ]}'"
    if !is_finite_number($seconds) || $seconds < 0;
  return bless { at => $self->{at} + $seconds }, ref $self;
}

# The earliest of the deadlines given, undef if none is
sub earliest ($class, @deadlines) {
  return reduce { $a->{at} <= $b->{at} ? $a : $b } grep {defined} @deadlines;
}

sub remaining ($self) {
  return max 0, $self->{at} - Sentry::Internal::Clock::system_monotonic();
}

sub has_passed ($self) {
  return Sentry::Internal::Clock::system_monotonic() >= $self->{at};
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Deadline - Internal: when the SDK must be done waiting

=head1 SYNOPSIS

  my $deadline = Sentry::Internal::Deadline->after($timeout);
  while (!$done && !$deadline->has_passed) {
    $select->can_read($deadline->remaining);
    ...
  }

=head1 DESCRIPTION

Internal; may change without notice. A point in time by the system's
monotonic clock (L<Sentry::Internal::Clock/"system_monotonic">): setting the
system's time does not move it, nor does a test's frozen clock
(L<Sentry::Test::Clock>) stop it. Immutable.

=head1 METHODS

=head2 after

  my $deadline = Sentry::Internal::Deadline->after(2.5);

The deadline the given seconds from now; croaks on what is no finite
number of at least 0.

=head2 extended_by

  my $until = Sentry::Internal::Deadline->after(0)->extended_by($shutdown_timeout);

The deadline the given seconds after this one.

=head2 earliest

  my $deadline = Sentry::Internal::Deadline->earliest($flush, $request);

The earliest of the deadlines; C<undef> ones (none) are left out, and if
all are, it returns C<undef>.

=head2 remaining

Seconds left, 0 once it passed.

=head2 has_passed

Whether it passed.

=cut
