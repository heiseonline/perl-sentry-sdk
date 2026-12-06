package Sentry::Internal::Integration::Log4perl::TracingCall;
use Sentry::Internal::Base;

use Sentry::Instrumentation qw(guarded);

# The lines of a message and its stack trace that one call of logconfess
# and its kin logs, as messages of its logger's category and level

sub new ($class, $on_message, $category, $level) {
  return bless {
    on_message => $on_message,
    category   => $category,
    level      => $level,
    lines      => [],
    open       => 1,
  }, $class;
}

# Whether the message is a line of the call's
sub take ($self, $category, $level, $parts) {
  return 0
    if !$self->{open}
    || $category ne $self->{category}
    || $level ne $self->{level};

  push $self->{lines}->@*,
    join($Log::Log4perl::JOIN_MSG_ARRAY_CHAR // '', map { $_ // '' } $parts->@*)
    =~ s/\n+\z//r;
  return 1;
}

# Records the lines taken and takes no more
sub close ($self) {
  return if !$self->{open};
  $self->{open} = 0;

  # Carp indents the frames of its stack trace, the message's lines are
  # as given
  my ($lines, @message) = ($self->{lines});
  push @message, shift $lines->@* while $lines->@* && $lines->[0] !~ /\A\t/;
  my @stack = map {s/\A\t//r} $lines->@*;
  return if !@message && !@stack;

  local ($!, $?);    ## no critic (Variables::RequireInitializationForLocalVars)
  guarded(sub {
    $self->{on_message}->(
      $self->@{qw(category level)},
      [join "\n", @message],
      @stack ? \@stack : undef
    );
  });
  return;
}

sub DESTROY ($self) {
  $self->close if ${^GLOBAL_PHASE} ne 'DESTRUCT';
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration::Log4perl::TracingCall - Internal: the lines one call
of logconfess logs

=head1 DESCRIPTION

Internal, for L<Sentry::Integration::Log4perl>. Collects the messages a
call of C<logconfess>, C<logcroak>, C<logcluck> or C<logcarp> logs, a line
of the stack trace each, and records them as one: when closed or when it
goes away. Messages of other categories or levels, and those
logged after it was closed (e.g. by a die or warn handler), are not its.

=head1 METHODS

=head2 new

  my $call = Sentry::Internal::Integration::Log4perl::TracingCall->new(
    sub ($category, $level, $parts, $stack) { ... },
    $category, $level);

Takes the code recording the message, and the logger's category and the
level of the call's lines. The code gets the message's lines as the only
part and the frames of the stack trace without their indentation, or
undef if there are none.

=head2 take

  return if $call->take($category, $level, \@parts);

Takes a message of the call's category and level as a line of it, until
it is closed. Returns whether it took it.

=head2 close

Records the lines taken, if any, and takes no more.

=cut
