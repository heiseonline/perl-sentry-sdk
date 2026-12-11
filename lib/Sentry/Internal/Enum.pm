package Sentry::Internal::Enum;
use Sentry::Internal::Base -base;

use Carp         qw(croak);
use Hash::Util   qw(lock_hashref);
use Scalar::Util qw(blessed);

# A closed set of values Sentry knows by their string, e.g. the statuses of
# spans. Instances are for code: names that fail to compile when misspelt,
# the behaviour of a value, parameters; they compare with ==. Data (events,
# spans, logs), which hooks and the wire get, holds their strings.
has 'value';

my %Instances;    # class => [instances, in the order declared]
my %Of_value;     # class => { value => instance }

# Declares an instance, for `use constant`:
#   use constant { OK => __PACKAGE__->instance('ok'), ... };
# Immutable: each is shared by the whole process.
sub instance ($class, $value, %attributes) {
  croak "$class has $value already" if $Of_value{$class}{$value};
  my $instance = bless { %attributes, value => $value }, $class;
  lock_hashref($instance);
  push $Instances{$class}->@*, $instance;
  return $Of_value{$class}{$value} = $instance;
}

sub all ($class) {
  return ($Instances{$class} // [])->@*;
}

# The instance of a string from outside the SDK, undef for none of them.
# An instance is itself, so that APIs take strings and constants alike.
sub parse ($class, $value) {
  return $value if blessed $value && $value->isa($class);
  return undef  if !defined $value || ref $value;
  return $Of_value{$class}{$value};
}

sub TO_JSON ($self) { return $self->value }

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Enum - Internal: base class of closed sets of values

=head1 SYNOPSIS

  package Sentry::Internal::SpanStatus;
  use Sentry::Internal::Base 'Sentry::Internal::Enum';

  use constant {
    OK    => __PACKAGE__->instance('ok'),
    ERROR => __PACKAGE__->instance('error'),
  };

  # Elsewhere
  $span->set_status(Sentry::Internal::SpanStatus::ERROR);
  my $status = Sentry::Internal::SpanStatus->parse('error');    # or undef
  $status == Sentry::Internal::SpanStatus::ERROR;                 # true
  $status->value;                                                 # 'error'

=cut
