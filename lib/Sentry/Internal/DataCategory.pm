package Sentry::Internal::DataCategory;
use Sentry::Internal::Base 'Sentry::Internal::Enum';

# What rate limits and client reports count by, see
# https://develop.sentry.dev/sdk/foundations/transport/rate-limiting/#definitions
use constant {
  DEFAULT           => __PACKAGE__->instance('default'),
  ERROR             => __PACKAGE__->instance('error'),
  TRANSACTION       => __PACKAGE__->instance('transaction'),
  SECURITY          => __PACKAGE__->instance('security'),
  ATTACHMENT        => __PACKAGE__->instance('attachment'),
  SESSION           => __PACKAGE__->instance('session'),
  PROFILE           => __PACKAGE__->instance('profile'),
  PROFILE_CHUNK     => __PACKAGE__->instance('profile_chunk'),
  REPLAY            => __PACKAGE__->instance('replay'),
  FEEDBACK          => __PACKAGE__->instance('feedback'),
  SPAN              => __PACKAGE__->instance('span'),
  MONITOR           => __PACKAGE__->instance('monitor'),
  LOG_ITEM          => __PACKAGE__->instance('log_item'),
  LOG_BYTE          => __PACKAGE__->instance('log_byte'),
  METRIC_BUCKET     => __PACKAGE__->instance('metric_bucket'),
  TRACE_METRIC      => __PACKAGE__->instance('trace_metric'),
  TRACE_METRIC_BYTE => __PACKAGE__->instance('trace_metric_byte'),
  INTERNAL          => __PACKAGE__->instance('internal'),
};

# The SDK's own data (client reports): never rate limited nor reported as
# discarded
sub is_internal ($self) {
  return $self == INTERNAL;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::DataCategory - Internal: the data categories of rate
limits and client reports

=head1 SYNOPSIS

  $client->record_lost_event($reason, Sentry::Internal::DataCategory::SPAN);

=cut
