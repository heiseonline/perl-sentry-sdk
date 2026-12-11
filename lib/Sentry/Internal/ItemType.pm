package Sentry::Internal::ItemType;
use Sentry::Internal::Base 'Sentry::Internal::Enum';

use Sentry::Internal::DataCategory ();

# category: a Sentry::Internal::DataCategory. Items carrying a batch of logs
# or metrics have the content type of the batch, and the category counting
# its size in client reports.
has [qw(category batch_content_type byte_category)];

sub _type ($value, $category, $batch = {}) {
  return __PACKAGE__->instance(
    $value,
    category           => $category,
    batch_content_type => $batch->{content_type},
    byte_category      => $batch->{byte_category},
  );
}

# https://develop.sentry.dev/sdk/foundations/envelopes/#items
use constant {
  ATTACHMENT =>
    _type(attachment => Sentry::Internal::DataCategory::ATTACHMENT),
  CHECK_IN      => _type(check_in => Sentry::Internal::DataCategory::MONITOR),
  CLIENT_REPORT =>
    _type(client_report => Sentry::Internal::DataCategory::INTERNAL),
  EVENT    => _type(event    => Sentry::Internal::DataCategory::ERROR),
  FEEDBACK => _type(feedback => Sentry::Internal::DataCategory::FEEDBACK),
  LOG      => _type(
    log => Sentry::Internal::DataCategory::LOG_ITEM,
    {
      content_type  => 'application/vnd.sentry.items.log+json',
      byte_category => Sentry::Internal::DataCategory::LOG_BYTE,
    }
  ),
  PROFILE       => _type(profile => Sentry::Internal::DataCategory::PROFILE),
  PROFILE_CHUNK =>
    _type(profile_chunk => Sentry::Internal::DataCategory::PROFILE_CHUNK),
  REPLAY_EVENT =>
    _type(replay_event => Sentry::Internal::DataCategory::REPLAY),
  REPLAY_RECORDING =>
    _type(replay_recording => Sentry::Internal::DataCategory::REPLAY),
  SECURITY => _type(security => Sentry::Internal::DataCategory::SECURITY),
  SESSION  => _type(session  => Sentry::Internal::DataCategory::SESSION),
  SESSIONS => _type(sessions => Sentry::Internal::DataCategory::SESSION),
  SPAN     => _type(span     => Sentry::Internal::DataCategory::SPAN),
  STATSD   => _type(statsd   => Sentry::Internal::DataCategory::METRIC_BUCKET),
  TRACE_METRIC => _type(
    trace_metric => Sentry::Internal::DataCategory::TRACE_METRIC,
    {
      content_type  => 'application/vnd.sentry.items.trace-metric+json',
      byte_category => Sentry::Internal::DataCategory::TRACE_METRIC_BYTE,
    }
  ),
  TRANSACTION =>
    _type(transaction => Sentry::Internal::DataCategory::TRANSACTION),
};

sub is_batch ($self) {
  return defined $self->batch_content_type;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::ItemType - Internal: the types of envelope items

=head1 SYNOPSIS

  Sentry::Envelope::Item->new(type => Sentry::Internal::ItemType::SESSION, ...);
  Sentry::Internal::ItemType::EVENT->category;    # Sentry::Internal::DataCategory::ERROR

=cut
