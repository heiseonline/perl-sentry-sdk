package Sentry::Result;
use Sentry::Internal::Base;

use B ();
use Carp qw(croak);

# A result is neither boolean nor number: ok(0) would be false, a failure
# true, and as number it would be an address. Used as either, it dies, so
# that `parse(...) or die` cannot pass a failure. Its string tells what it
# holds, for messages.
use overload bool => sub (@) { croak _misused('boolean') },
  '0+' => sub (@) { croak _misused('number') },
  '""' => \&_as_string,
  fallback => 1;

sub _misused($as) {
  return "Sentry::Result used as $as; call is_ok or value_or";
}

# [is_ok, value or reason, detail], read-only: results are shared, e.g.
# frozen in constants
sub ok($class, $value) {
  return _frozen(bless [true, $value], _class($class, 'ok'));
}

sub fail($class, $reason, $detail = undef) {
  croak 'A reason of Sentry::Result is a non-empty string, e.g. a constant'
    if !defined $reason || ref $reason || !length $reason;
  return _frozen(bless [false, $reason, $detail], _class($class, 'fail'));
}

sub _frozen($self) {
  Internals::SvREADONLY($_, 1) for $self->@*;
  Internals::SvREADONLY($self->@*, 1);
  return $self;
}

# $result->ok would read like is_ok
sub _class($class, $constructor) {
  croak "Sentry::Result->$constructor makes a result; ask a result is_ok"
    if ref $class;
  return $class;
}

sub is_ok($self) {
  return $self->[0];
}

sub value($self) {
  croak 'No value of a failed result: ' . _described_failure($self)
    if !$self->[0];
  return $self->[1];
}

sub reason($self) {
  return $self->[0] ? undef : $self->[1];
}
sub detail($self) {
  return $self->[0] ? undef : $self->[2];
}

# For logs: a detail that is an error ends without its newline
sub message($self) {
  return undef if $self->[0];
  my ($reason, $detail) = $self->@[1, 2];
  return defined $detail ? "$reason: " . ("$detail" =~ s/\n\z//r) : $reason;
}

sub value_or($self, $on_failure) {
  return $self->[0] ? $self->[1] : $on_failure->($self->[1], $self->[2]);
}

# References by identity, without running their own stringification
sub _described_failure($self) {
  my ($reason, $detail) = $self->@[1, 2];
  return $reason if !defined $detail;
  return (
    "$reason (" .
    (ref $detail ? overload::StrVal($detail) : $detail) .
    ')'
  );
}

# Plain values by content, references by identity
sub _as_string($self, @) {
  my ($is_ok, @held) = $self->@*;
  pop @held if !$is_ok && !defined $held[1];
  return (
    ($is_ok ? 'ok' : 'fail') .
    '(' .
    join(
      ', ',
      map {
        !defined ? 'undef' : ref ? overload::StrVal($_) : B::perlstring($_)
      } @held,
    ) .
    ')'
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Result - A value, or the reason there is none

=head1 SYNOPSIS

  my $dsn = Sentry::DSN->parse($string)->value_or(sub ($reason, $detail) {
    die "Not a DSN: $reason\n";
  });

  sub parse_port ($string) {
    return Sentry::Result->fail(NOT_A_NUMBER, $string)
      if $string !~ /\A\d+\z/;
    return Sentry::Result->ok(0+ $string);
  }

=head1 DESCRIPTION

What parsing and validating functions of the SDK return instead of
C<undef> for everything that went wrong: the caller learns why. A reason
is a constant of the module producing it (e.g.
L<Sentry::DSN/"NO_PROJECT_ID">), to compare; the optional detail tells
more, e.g. the value that was refused, for messages and logs.

A result is no boolean: C<< Sentry::Result->ok(0) >> is a success, and a failure would be
true. Used as boolean or number, it dies; ask L</is_ok> or use
L</value_or>. As string it shows what it holds, e.g.
C<fail("no project id")>, for messages: references by identity, but
plain values as they are, so a result holding a secret string shows it.
A result cannot be changed; what a reference in it refers to can.

=head1 CONSTRUCTORS

=head2 ok

  my $result = Sentry::Result->ok($value);

=head2 fail

  my $result = Sentry::Result->fail($reason);
  my $result = Sentry::Result->fail($reason, $detail);

The reason is a non-empty string, e.g. a constant; the detail anything.

Class methods only: called on a result, where they would read like
L</is_ok>, they die.

=head1 METHODS

=head2 is_ok

Whether it is a success.

=head2 value

The value of a success; dies with the reason (and detail) of a failure.

=head2 value_or

  my $value = $result->value_or(sub ($reason, $detail) {...});

The value of a success, else what the code returns for the reason and
detail.

=head2 reason, detail

Of a failure; C<undef> for a success.

=head2 message

  logger->warn("Not connecting: " . $result->message);

The reason of a failure and its detail, if any, as text for messages,
e.g. C<missing methods: Foo::fetch>; C<undef> for a success.

=cut
