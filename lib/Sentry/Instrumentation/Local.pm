package Sentry::Instrumentation::Local;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(local_value local_elements);

# What `local` does, for as long as the returned object lives instead of
# the enclosing block: the phases of a wrapper (see
# Sentry::Integration::Base's patch) set values for the call of the
# original code, which runs outside of them. The state of the call holds
# the object; it goes when the call returned or perl unwound it.

sub local_value($ref, $value) {
  my $self = bless [$ref, $$ref], __PACKAGE__;
  $$ref = $value;
  return $self;
}

use constant _PER_ELEMENT => 3; # key, existed, value

# Elements not there before are deleted again. Flat: [hash, (key, existed,
# value) ...], made per instrumented call.
sub local_elements($hash, %values) {
  my $self = bless [$hash], __PACKAGE__;
  for my $key (keys %values) {
    push @$self, $key, exists $hash->{$key}, $hash->{$key};
    $hash->{$key} = $values{$key};
  }
  return $self;
}

sub DESTROY($self) {
  my ($target, @before) = @$self;
  if (ref $target ne 'HASH') {
    $$target = $before[0];
    return;
  }
  while (my ($key, $existed, $value) = splice @before, 0, _PER_ELEMENT) {
    if ($existed) {
      $target->{$key} = $value;
    } else {
      delete $target->{$key};
    }
  }
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Local - What local does, for the call of a wrapped method

=head1 SYNOPSIS

  use Sentry::Instrumentation::Local qw(local_value local_elements);

  before => sub ($integration, $context, @args) {
    return {
      nested => local_value(\$In_query, 1),
      env    => local_elements(\%ENV, TRACEPARENT => $traceparent),
    };
  },

=head1 DESCRIPTION

The phases of L<Sentry::Integration::Base/"patch"> run before and after
the original code, not around it, so C<local> in a phase would end with
the phase. These functions set a value until the object they return goes:
returned as (part of) the state of the call, that is once the call
returned or its exception passed. A closure that keeps the state (or
the object) beyond the call, e.g. a callback, keeps the value set as well.
Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 FUNCTIONS

=head2 local_value

  my $restore = local_value(\$variable, $value);

Sets the scalar, and the value before back once C<$restore> goes.

=head2 local_elements

  my $restore = local_elements(\%hash, key => $value, ...);

Sets the elements, and those before back once C<$restore> goes; elements
that did not exist are deleted again.

=cut
