package Local::EventsAtExit;
use Sentry::Base;

use Sentry::JSON qw(decode_json encode_json);
use Sentry::SDK;
use Sentry::Transport::Memory;

# For tests running a program in a process of its own: `perl
# -MLocal::EventsAtExit` initializes the SDK at once, before the program
# is compiled, and prints the error events to STDOUT as the very last
# thing, a JSON summary per line. The program may init again with other options
# (`Local::EventsAtExit->init(\%options)`), or only itself
# (`-MLocal::EventsAtExit=manual`).

my $Transport = Sentry::Transport::Memory->new;

sub import ($class, $mode = 'init') {
  $class->init if $mode ne 'manual';
  return;
}

sub init ($class, $options = {}) {
  Sentry::SDK->init({ $options->%*, transport => $Transport });
  return;
}

# The exceptions, oldest cause first, with their innermost frame
sub _summary ($captured) {
  my $event = decode_json(encode_json($captured));
  return {
    level      => $event->{level},
    exceptions => [
      map {
        my $frames = ($_->{stacktrace} // {})->{frames} // [];
        my $frame  = $frames->[-1];
        +{
          type      => $_->{type},
          value     => $_->{value},
          mechanism => {
            $_->{mechanism}->%*, handled => $_->{mechanism}{handled} ? 1 : 0
          },
          frame => $frame
            && join(':', map { $_ // '' } $frame->@{qw(function lineno)}),
        }
      } $event->{exception}{values}->@*
    ],
  };
}

# Defined before any END block of the program, so it runs after them
END {
  print STDOUT encode_json(_summary($_)), "\n"
    for grep { !defined $_->{type} } $Transport->events->@*;
}

1;
