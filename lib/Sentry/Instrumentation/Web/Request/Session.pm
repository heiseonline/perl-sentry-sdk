package Sentry::Instrumentation::Web::Request::Session;
use Sentry::Internal::Base -base;

use Sentry::Instrumentation                  qw(guarded);
use Sentry::Internal::Logger                 qw(logger);
use Sentry::Internal::ReleaseHealth::Session qw(REQUEST);
use Sentry::Internal::Try                    qw(try_catch);

# The release health session of a request served
# (https://develop.sentry.dev/sdk/telemetry/sessions/#session-modes).
# Without one, the errors of the request would count for the session of
# the process.

# A Sentry::Internal::ReleaseHealth::Session, none without
# auto_session_tracking or release
has session => (is => 'ro');

# On the isolation scope of the request, whose unit of work begins without
# session. Undef if none started (without auto_session_tracking, release or
# client): nothing to end.
sub start ($class, $context, $isolation) {
  return undef if !$context->options->auto_session_tracking;
  my $core    = $context->core;
  my $session = try_catch(
    sub { $core->start_session($isolation, REQUEST) },
    sub ($error) {
      logger->error("Sentry::SDK failed to start a session: $error");
      return undef;
    }
  ) // return undef;

  # Blessed, not checked by new: every request starts one
  return bless { session => $session }, $class;
}

# Once. The session knows from the events captured whether the request
# failed: an error dropped by ignore_errors or before_send leaves it
# alone, as the protocol says. One its process died of has been sent
# already.
sub end ($self, $context) {
  my $session = delete $self->{session} or return $self;
  guarded(sub { $context->core->end_session($session) });
  return $self;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::Request::Session - Internal: the release health session of a request

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
session of L<Sentry::Instrumentation::Web::Request>, started with it and
ended once.

=head1 METHODS

=head2 start

  my $session = Sentry::Instrumentation::Web::Request::Session->start(
    $call_context, $isolation_scope);

Undef if none started: without C<auto_session_tracking>, release or client.

=head2 session

=head2 end

  $session->end($call_context);

=cut
