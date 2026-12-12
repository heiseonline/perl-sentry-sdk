package Fixture::DieHandler;
use Sentry::Internal::Base;

# Fixture of t/integration-die-handler.t: the test asserts its lines
# literally; change both together.

use Exporter qw(import);
use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::Integration::DieHandler;
use Sentry::Internal::JSON qw(decode_json encode_json);

our @EXPORT_OK = qw(calls_confess calls_croak calls_throws_parsed
  calls_throws_string captured_frames dies_with_other_text throws_newline
  throws_string wraps wraps_unregistered);

sub throws_string       { die 'boom' }
sub throws_newline      { die "boom\n" }
sub calls_throws_string { throws_string() }

# A library reporting the caller's mistake, the textbook use of Carp
package Fixture::DieHandler::Lib {
  use Carp qw(confess croak);
  sub checks    { croak 'bad argument' }
  sub confesses { confess 'confessed' }
}

sub calls_croak   { Fixture::DieHandler::Lib::checks() }
sub calls_confess { Fixture::DieHandler::Lib::confesses() }

# An exception class whose own frames method rebuilds the stack from a
# message (here: one frame), missing the place it was thrown and naming
# packages after the subroutines, as hand-written adapters for older SDKs did
package Fixture::DieHandler::ParsedTrace {
  sub new    ($class, $frames) { bless { frames => $frames }, $class }
  sub frames ($self)           { $self->{frames} }
}

sub throws_parsed ($frames) {
  die Fixture::DieHandler::ParsedTrace->new($frames);
}

sub calls_throws_parsed ($frames) {
  throws_parsed($frames);
}

# Dies, as CGI::Application's call_hook, with a message made of the
# exception it caught
sub wraps ($code) {
  eval { $code->() };
  die "Wrapped: $@" if $@;
}

sub wraps_unregistered ($code) {
  eval { $code->() };
  die "Wrapped: $@" if $@;
}

# With an exception in $@ that its message is not made of
sub dies_with_other_text ($code) {
  eval { $code->() };
  die "Wrapped: other\n";
}

Sentry::Integration::DieHandler->register_rethrowing_sub(__PACKAGE__ . "::$_",
  qr/Wrapped: /)
  for qw(wraps dies_with_other_text);

# The frames of the event of $exception
sub captured_frames ($exception) {
  my $transport = Mock::Sentry::Transport::HTTP->new;
  Sentry::Client->new(transport => $transport)->capture_exception($exception);
  my $stacktrace
    = $transport->events_sent->[0]{exception}{values}[0]{stacktrace};
  return decode_json(encode_json($stacktrace))->{frames};
}

sub throws_mojo_exception () {
  require Mojo::Exception;
  die Mojo::Exception->new("thrown\n");
}

# Throws the message of throws_newline at another place
sub throws_newline_elsewhere { die "boom\n" }

# What an eval of the application catches, for the frame of that eval
sub caught_croak () {
  eval { calls_croak() };
  return $@;
}

sub caught_confess () {
  eval { calls_confess() };
  return $@;
}

sub caught_throws_parsed ($frames) {
  eval { calls_throws_parsed($frames) };
  return $@;
}

sub caught_rethrown_parsed ($frames) {
  eval {
    eval { calls_throws_parsed($frames) };
    die $@;
  };
  return $@;
}

# A wrapper around code throwing $exception
sub wraps_throwing ($exception) {
  wraps(sub { die $exception });
}

sub wraps_wraps_throwing ($exception) {
  wraps(sub { wraps_throwing($exception) });
}

1;
