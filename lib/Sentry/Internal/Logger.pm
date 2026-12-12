package Sentry::Internal::Logger;
use Sentry::Internal::Base -base;

use Exporter                  qw(import);
use List::Util                qw(any);
use Sentry::Internal::Clock   ();
use Sentry::Internal::Process ();
use Sentry::Env               ();

our @EXPORT_OK = qw(logger);

use constant _REPEAT_INTERVAL => 60;
use constant _PRUNE_THRESHOLD => 100;

has context => (default => 'Sentry');
has active_contexts => (
  is      => 'rw',
  default => sub { _contexts_from_env(Sentry::Env::get('SENTRY_DEBUG')) }
);
has _last_reported => (is => 'lazy', default => sub { {} });    # line => epoch

# SENTRY_DEBUG=1 (or another flag word, see Sentry::Env) enables all
# contexts, SENTRY_DEBUG=Tracing,Sentry::Transport::* only matching ones.
# Contexts are matched as substrings with `*` as wildcard, deliberately no
# regexes, so no value can make logging die.
sub _contexts_from_env ($value) {
  return [] if !defined $value;
  my $flag = Sentry::Env::flag($value);
  return $flag ? ['*'] : [] if defined $flag;
  return [grep {length} split /,/, $value];
}

sub _should_print ($self, $context) {
  return any { $context =~ _glob_to_regex($_) } $self->active_contexts->@*;
}

sub _glob_to_regex ($glob) {
  my $regex = join '.*', map {quotemeta} split /\*/, $glob, -1;
  return qr/$regex/;
}

# Never STDOUT: under CGI that is the HTTP response body
sub _print ($self, $line) {
  chomp $line;
  print STDERR "$line\n";
  return;
}

sub log ($self, $message, $context = $self->context) {
  $context = _public_name($context);
  $self->_print("[$context] $message") if $self->_should_print($context);
  return;
}

# Whether log prints for $context: what costs to find out or may be said
# only once waits until someone reads it
sub is_logging ($self, $context = $self->context) {
  return $self->_should_print(_public_name($context));
}

sub warn ($self, $message, $context = $self->context) {
  $self->_report(WARNING => $message, _public_name($context));
}

sub error ($self, $message, $context = $self->context) {
  $self->_report(ERROR => $message, _public_name($context));
}

# Contexts are package names. Those of internal modules are shown as if
# outside Sentry::Internal::, so that SENTRY_DEBUG=Sentry::Transport::*
# covers the whole transport, internal or not.
sub _public_name ($context) {
  return $context =~ s/\ASentry::Internal::/Sentry::/r;
}

# Problems must be visible in production, but an unreachable Sentry must not
# write a line per event. While debugging, every occurrence is of interest.
sub _report ($self, $level, $message, $context) {
  chomp $message;
  my $line = "[$context] $level: $message";
  return if !$self->_should_print($context) && $self->_is_repeated($line);

  $self->_print($line);
  return;
}

sub _is_repeated ($self, $line) {
  # Not a test's clock: a frozen one would keep repeated lines quiet
  my $now           = Sentry::Internal::Clock::system_monotonic();
  my $last_reported = $self->_last_reported;

  my $last = $last_reported->{$line};
  return 1 if defined $last && $last > $now - _REPEAT_INTERVAL;

  # Messages contain variable data (e.g. exception texts), so forget expired
  # ones to keep memory bounded
  if (keys $last_reported->%* >= _PRUNE_THRESHOLD) {
    delete $last_reported->@{
      grep { $last_reported->{$_} <= $now - _REPEAT_INTERVAL }
        keys $last_reported->%* };
  }

  $last_reported->{$line} = $now;
  return 0;
}

# The option debug of an init: all contexts, none, or (undef) those of
# SENTRY_DEBUG. Each init sets it anew: the debug of an earlier one must
# not outlive it.
sub set_debug ($self, $debug) {
  $self->active_contexts(
    defined $debug
    ? ($debug ? ['*'] : [])
    : _contexts_from_env(Sentry::Env::get('SENTRY_DEBUG')));
  return;
}

# For tests: what keeps memory bounded is not to be seen otherwise
sub remembered_lines ($self) {
  my @lines = sort keys $self->_last_reported->%*;
  return @lines;
}

my $Instance;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_WARNINGS,
  __PACKAGE__, sub { undef $Instance });

sub logger() {
  $Instance //= Sentry::Internal::Logger->new;
  return $Instance;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Logger - Internal: the SDK's diagnostic messages

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Prints the
debug messages of the SDK to STDERR (never STDOUT, which is the response of
a CGI request) per context, and warnings and errors, repeated ones at most
once a minute unless debugging. Enabled with L<Sentry::SDK/"debug"> or
C<SENTRY_DEBUG>. C<is_logging($context)> tells whether debug messages of a
context are printed, for messages that cost to make or are said once.

=head1 FOR TESTS

=head2 remembered_lines

The warnings and errors it remembers having printed lately, sorted: those
it keeps quiet when repeated.

=cut
