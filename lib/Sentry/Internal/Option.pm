package Sentry::Internal::Option;
use Sentry::Internal::Base -base;

use Sentry::Env            ();
use Sentry::Internal::Try  qw(try_catch);
use Sentry::Internal::Type qw(CODE FLAG one_of STRING);
use Sentry::Result         ();

# The declaration of an option of Sentry::SDK->init, see Sentry::Options:
# everything the SDK knows about it, in one place.

# Why a value is no value of the option; the detail tells what it takes
use constant INVALID => 'invalid';

# The groups of the options in the reference (Sentry::SDK, init), in its
# order
use constant TOPICS => (
  'Basics',               'Errors',
  'Tracing',              'Logs and metrics',
  'User feedback',        'Privacy',
  'Limits of event data', 'Integrations',
  'Sending',
);

has name => (required => 1, isa => STRING);

# A validator (see Sentry::Internal::Type): the value to keep, or dies
# with what the option takes
has validator => (required => 1, isa => CODE);

# Whether the validator also gets all options given, to check the value
# against others
has with_options => (isa => FLAG, default => !!0);

# Code the application gives: a hook or a sampler
has callback => (isa => FLAG, default => !!0);

# A constant, or code returning it, called for every Sentry::Options made
# without a value
has default => (
  isa => sub ($value) {
    die "not a constant or code reference\n"
      if ref $value && ref $value ne 'CODE';
    $value;
  }
);

# Read from the environment variable SENTRY_<NAME> if not given, as it
# is or turned into a value by env_parser, e.g. a list of names
has env        => (isa => FLAG, default => !!0);
has env_parser => (isa => CODE);

# Taken by the transport (see Sentry::Transport::Http->from_options)
has transport => (isa => FLAG, default => !!0);

# Where the reference documents it (see TOPICS), under the heading named
# doc, which some options share; none for the SDK's own options
has topic => (isa => one_of(TOPICS));
has doc   => (is  => 'lazy', default => sub ($self) { $self->name });

sub is_internal ($self) {
  return scalar $self->name =~ /\A_/;
}

sub variable ($self) {
  return $self->env ? 'SENTRY_' . uc $self->name : undef;
}

sub default_value ($self) {
  my $default = $self->default;
  return ref $default ? scalar $default->() : $default;
}

# The value to keep, or why it is invalid. $given: all options given, for
# options checked against others.
sub parse ($self, $value, $given = {}) {
  return try_catch(
    sub {
      Sentry::Result->ok(
        scalar $self->validator->($value, $self->with_options ? $given : ()));
    },
    sub ($error) { Sentry::Result->fail(INVALID, $error =~ s/\n\z//r) }
  );
}

# The value of the environment variable, undef if unset or empty. Its
# words parsed: see env_parser.
sub from_env ($self, $given = {}) {
  my $variable = $self->variable             // return undef;
  my $value    = Sentry::Env::get($variable) // return undef;
  my $parse    = $self->env_parser // return Sentry::Result->ok($value);
  return try_catch(
    sub { Sentry::Result->ok(scalar $parse->($value, $given)) },
    sub ($error) { Sentry::Result->fail(INVALID, $error =~ s/\n\z//r) }
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Option - Internal: the declaration of an option

=head1 SYNOPSIS

  my $option = Sentry::Options->declaration('traces_sample_rate');
  my $rate   = $option->parse('0.5')->value;    # 0.5

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

What the SDK knows about an option of L<Sentry::SDK/"init">: its
validator and default, its environment variable, whether the transport
takes it, and where the reference documents it. L<Sentry::Options> holds
one for each option.

=head1 METHODS

=head2 parse

  my $result = $option->parse($value, \%given);

A L<Sentry::Result>: the value to keep, or the reason C<INVALID> with
what the option takes as detail.

=head2 from_env

  my $result = $option->from_env(\%given);

C<undef> without the environment variable, else a L<Sentry::Result> of
its value, parsed into what the option takes (not yet validated).

=head2 variable, default_value, is_internal

The name of the environment variable (C<undef> if none), the default (a
new copy of lists), and whether it is the SDK's own.

=cut
