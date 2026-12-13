package Sentry::Instrumentation::Outcome;
use Sentry::Internal::Base;

use constant {
  _RETURNED => 0,
  _FAILED => 1,
  _ERROR => 2,
  _WANT => 3,
  _RESULT => 4,
  _REPLACED => 5,
};

# Made per instrumented call that has phases after it: an array, as cheap
# as it gets
sub returned($class, $want, $replaced, $result) {
  return bless [true, false, undef, $want, $result, !!$replaced], $class;
}

sub unwound($class, $failed, $error, $want, $replaced) {
  return bless [false, !!$failed, $error, $want, [], !!$replaced], $class;
}

sub has_returned($self) {
  $self->[_RETURNED];
}
sub has_failed($self) {
  $self->[_FAILED];
}
sub error($self) {
  $self->[_ERROR];
}
sub want($self) {
  $self->[_WANT];
}
sub result($self) {
  $self->[_RESULT]->@*;
}
sub value($self) {
  $self->[_RESULT][0];
}

sub has_replaced_arguments($self) {
  $self->[_REPLACED];
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Outcome - How an instrumented call ended

=head1 SYNOPSIS

  after => sub ($integration, $context, $span, $outcome) {
    $span->set_status('error') if $outcome->has_returned && !$outcome->value;
  },

=head1 DESCRIPTION

What the phases C<after>, C<finally> and C<result> of
L<Sentry::Integration::Base/"patch"> are given about the call of the
original code. Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 has_returned

Whether the original code returned.

=head2 has_failed

Whether it died, or the program is exiting with an error status. Neither
C<has_returned> nor C<has_failed> is true when the call was left by C<exit(0)>
or loop control (C<next> out of a subroutine).

=head2 error

The exception the original code died with, if known.

=head2 has_replaced_arguments

Whether the original got the arguments of the phase C<arguments>: not if
there is none or it died. What that phase hands over to the original (e.g.
a callback ending the span later) did not happen otherwise, and C<after>
or C<finally> take over.

=head2 want

The context of the call, as C<wantarray> tells: true for list context,
false for scalar context, undef for void context.

=head2 result

The values returned, as a list: none in void context, one in scalar
context.

=head2 value

The first value returned: the result of a call in scalar context.

=cut
