package Sentry::Internal::TransactionSource;
use Sentry::Internal::Base 'Sentry::Internal::Enum';

use Sentry::Internal::Logger qw(logger);

has '_rank';

# The attribute of a root span holding its source
use constant ATTRIBUTE => 'sentry.segment.name.source';

# How the name of a transaction (a root span) was made, see
# https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/transaction/#transaction-annotations.
# Ranked by how telling the name is: the one the application gave (custom)
# is the one it groups by, the URL's the least telling.
use constant {
  CUSTOM    => __PACKAGE__->instance('custom',    _rank => 4),
  ROUTE     => __PACKAGE__->instance('route',     _rank => 3),
  VIEW      => __PACKAGE__->instance('view',      _rank => 2),
  COMPONENT => __PACKAGE__->instance('component', _rank => 2),
  TASK      => __PACKAGE__->instance('task',      _rank => 2),
  URL       => __PACKAGE__->instance('url',       _rank => 1),
};

# The source given by an application or integration: custom without one,
# and for one Sentry does not know, with a warning
sub of ($class, $source) {
  return CUSTOM if !defined $source;
  my $known = $class->parse($source);
  return $known if $known;
  logger->warn(
    qq{Taking the transaction source "$source" as custom: one of }
      . join ', ',
    map { $_->value } $class->all
  );
  return CUSTOM;
}

# Whose name a name of $other must not replace
sub outranks ($self, $other) {
  return $self->_rank > $other->_rank;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::TransactionSource - Internal: how the name of a
transaction was made

=head1 SYNOPSIS

  my $source = Sentry::Internal::TransactionSource->of($given);    # custom if undef
  $span->set_name($name, Sentry::Internal::TransactionSource::ROUTE);
  Sentry::Internal::TransactionSource::ROUTE->outranks($source);
  $attributes->{ +Sentry::Internal::TransactionSource::ATTRIBUTE };

=cut
