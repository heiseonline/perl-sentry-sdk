package Local::Event;
use Sentry::Internal::Base;

use Exporter 'import';
use Local::Match qw(anything hex_id of_type timestamp uuid);

our @EXPORT_OK = qw(message_event thrown_exception throw_frames throw_frame);

# The whole event of a captured message as Sentry::Test has it, to compare
# with is_matching: what the test names, the rest as the SDK fills it in.
# What depends on the machine (host, OS, perl, installed integrations) and
# the ids and times are matched by kind.
sub message_event (%fields) {
  return {
    contexts => {
      os      => of_type('HASH'),
      runtime => of_type('HASH'),
      trace   => { span_id => hex_id(16), trace_id => uuid() },
    },
    environment => 'production',
    event_id    => uuid(),
    level       => 'info',
    platform    => 'perl',
    sdk         => of_type('HASH'),
    server_name => anything(),
    timestamp   => timestamp(),
    %fields,
  };
}

# Sentry lists the exception thrown last after the causes it carried: an
# empty hash for an event without one, so that its fields read as undef
sub thrown_exception ($event) {
  my $values = $event->{exception} && $event->{exception}{values};
  return $values && $values->@* ? $values->[-1] : {};
}

# Outermost first, as Sentry has them
sub throw_frames ($event) {
  my $stacktrace = thrown_exception($event)->{stacktrace};
  return $stacktrace ? $stacktrace->{frames} : [];
}

# Where the exception was thrown
sub throw_frame ($event) {
  return throw_frames($event)->[-1];
}

1;
