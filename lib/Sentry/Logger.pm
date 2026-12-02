package Sentry::Logger;
use Mojo::Base -base, -signatures;

use Exporter qw(import);
use List::Util 'any';

our @EXPORT_OK = qw(logger);

has context         => 'Sentry';
has active_contexts => sub { _contexts_from_env($ENV{SENTRY_DEBUG}) };

# SENTRY_DEBUG=1 enables all contexts, SENTRY_DEBUG=Tracing,Sentry::Transport::*
# only matching ones. Contexts are matched as substrings with `*` as wildcard,
# deliberately no regexes, so no value can make logging die.
sub _contexts_from_env ($value) {
  return [] unless $value;
  return ['*'] if $value eq '1';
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
sub _print ($self, $message, $context) {
  return unless $self->_should_print($context);
  print STDERR qq{[$context] $message\n};
}

sub log ($self, $message, $context = $self->context) {
  $self->_print($message, $context);
}

sub warn ($self, $message, $context = $self->context) {
  $self->_print($message, $context);
}

sub error ($self, $message, $context = $self->context) {
  $self->_print($message, $context);
}

sub enable ($self) {
  $self->active_contexts(['*']);
}

my $Instance;

sub logger() {
  $Instance //= Sentry::Logger->new;
  return $Instance;
}

1;
