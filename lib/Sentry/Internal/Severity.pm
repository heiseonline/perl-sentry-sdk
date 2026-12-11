package Sentry::Internal::Severity;
use Sentry::Internal::Base 'Sentry::Internal::Enum';

use Sentry::Severity ();

# log_level: that of Sentry logs, which says warn for warning
has [qw(log_level _rank)];

# Applications have the levels as strings, in Sentry::Severity
use constant {
  DEBUG => __PACKAGE__->instance(
    Sentry::Severity::DEBUG,
    _rank     => 1,
    log_level => 'debug'
  ),
  INFO => __PACKAGE__->instance(
    Sentry::Severity::INFO,
    _rank     => 2,
    log_level => 'info'
  ),
  WARNING => __PACKAGE__->instance(
    Sentry::Severity::WARNING,
    _rank     => 3,
    log_level => 'warn'
  ),
  ERROR => __PACKAGE__->instance(
    Sentry::Severity::ERROR,
    _rank     => 4,
    log_level => 'error'
  ),
  FATAL => __PACKAGE__->instance(
    Sentry::Severity::FATAL,
    _rank     => 5,
    log_level => 'fatal'
  ),
};

sub reaches ($self, $threshold) {
  return $self->_rank >= $threshold->_rank;
}

# Counted as an error of the session, see
# https://develop.sentry.dev/sdk/telemetry/sessions/#error-counting
sub is_error ($self) {
  return $self->reaches(ERROR);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Severity - Internal: the levels of events, breadcrumbs
and logs

=head1 SYNOPSIS

  my $severity = Sentry::Internal::Severity->parse('warning');
  $severity->reaches(Sentry::Internal::Severity::INFO);    # true
  $severity->log_level;                                     # 'warn'

=cut
