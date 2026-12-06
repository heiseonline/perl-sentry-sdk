package Local::Event;
use Sentry::Base;

use Exporter 'import';
use Local::Match qw(anything hex_id of_type timestamp uuid);

our @EXPORT_OK = qw(message_event error_event);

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

# The whole event of a captured exception, likewise. $exception: the
# exception value without its stack trace and the fingerprint of its
# context lines (group_by_context_line), which depend on the caller.
sub error_event ($exception, %fields) {
  return message_event(
    level       => 'error',
    fingerprint => of_type('ARRAY'),
    exception   => {
      values => [{
        mechanism  => { handled => !!1, type => 'generic' },
        stacktrace => of_type('HASH'),
        $exception->%*,
      }]
    },
    %fields,
  );
}

1;
