package Sentry::Internal::Type;
use Sentry::Internal::Base;

use Exporter                qw(import);
use List::Util              qw(any);
use Scalar::Util            qw(blessed);
use Sentry::Env             ();
use Sentry::Internal::Value qw(is_finite_number is_fraction);

# Validators: code that returns the value to keep, or dies with the reason
# ("not a ...\n"). Attributes take them as isa (see Sentry::Internal::Base),
# options in their declaration (see Sentry::Options), which name the
# attribute or option and the value in front of the reason.
our @EXPORT_OK = qw(ARRAY CODE FLAG GZIP_LEVEL HASH NON_NEGATIVE_INTEGER
  NON_NEGATIVE_NUMBER POSITIVE_INTEGER POSITIVE_NUMBER RATE STRING
  can_do instance_of one_of);

use constant {
  ARRAY => sub ($value) {
    die "not an array reference\n" if ref $value ne 'ARRAY';
    $value;
  },
  CODE => sub ($value) {
    die "not a code reference\n" if ref $value ne 'CODE';
    $value;
  },
  HASH => sub ($value) {
    die "not a hash reference\n" if ref $value ne 'HASH';
    $value;
  },
  STRING => sub ($value) {
    die "not a string\n" if ref $value;
    $value;
  },

  # Perl's booleans, JSON booleans from configuration files and the flag
  # words of the environment, as native booleans
  FLAG => sub ($value) {
    Sentry::Env::flag($value)
      // die "not a boolean or flag (${\ Sentry::Env::FLAG_WORDS })\n";
  },

  NON_NEGATIVE_INTEGER => sub ($value) {
    die "not a non-negative integer\n"
      if ref $value || $value !~ /\A[0-9]+\z/;
    0+ $value;
  },
  POSITIVE_INTEGER => sub ($value) {
    die "not a positive integer\n"
      if ref $value || $value !~ /\A[1-9][0-9]*\z/;
    0+ $value;
  },
  NON_NEGATIVE_NUMBER => sub ($value) {
    die "not a non-negative number\n"
      if !(is_finite_number($value) && $value >= 0);
    0+ $value;
  },
  POSITIVE_NUMBER => sub ($value) {
    die "not a positive number\n"
      if !(is_finite_number($value) && $value > 0);
    0+ $value;
  },

  # gzip's levels; 0 means no compression
  GZIP_LEVEL => sub ($value) {
    die "not an integer from 0 to 9\n" if ref $value || $value !~ /\A[0-9]\z/;
    0+ $value;
  },

  # A sample rate or probability
  RATE => sub ($value) {
    die "not a number between 0 and 1\n" if !is_fraction($value);
    0+ $value;
  },
};

# An object of one of the classes (or a subclass)
sub instance_of (@classes) {
  my $expected = join ' or ', @classes;
  return sub ($value) {
    die "not a $expected\n"
      if !blessed $value || !any { $value->isa($_) } @classes;
    return $value;
  };
}

# An object with the methods, e.g. one handed in by the application
sub can_do (@methods) {
  my $expected = join ' and ', @methods;
  return sub ($value) {
    die "not an object with the methods $expected\n"
      if !blessed $value || any { !$value->can($_) } @methods;
    return $value;
  };
}

# One of the strings
sub one_of (@words) {
  my %known    = map { ($_ => !!1) } @words;
  my $expected = join ', ', @words;
  return sub ($value) {
    die "not one of $expected\n" if ref $value || !$known{$value};
    return $value;
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Type - Internal: validators of attributes and options

=head1 SYNOPSIS

  use Sentry::Internal::Type qw(CODE POSITIVE_NUMBER instance_of);

  has timeout => (isa => POSITIVE_NUMBER, default => 2);
  has dsn     => (required => 1, isa => instance_of('Sentry::DSN'));

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

A validator is a code reference that returns the value to keep, e.g. a
number for a numeric string or a native boolean for a flag word, or dies
with the reason, a line like C<not a positive number>. Constructors (see
L<Sentry::Internal::Base>) and L<Sentry::Options> put the name and the
value in front of it.

=head1 VALIDATORS

C<ARRAY>, C<CODE>, C<HASH>, C<STRING>, C<FLAG>, C<GZIP_LEVEL> (0 to 9) (a boolean or flag word,
see L<Sentry::Env/flag>), C<NON_NEGATIVE_INTEGER>, C<POSITIVE_INTEGER>,
C<NON_NEGATIVE_NUMBER>, C<POSITIVE_NUMBER>, C<RATE> (a number from 0 to 1).

=head2 instance_of

  isa => instance_of('Sentry::DSN')

An object of one of the classes or a subclass.

=head2 can_do

  isa => can_do('event')

An object with all the methods.

=head2 one_of

  isa => one_of(qw(none small medium always))

One of the strings.

=cut
