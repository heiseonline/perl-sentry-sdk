package Sentry::Internal::Unhandled;
use Sentry::Internal::Base;

use Carp                                     ();
use Sentry::Internal::Client::Cores          ();
use Sentry::Internal::Client::ExceptionEvent ();
use Sentry::Internal::ReportedExceptions     ();
use Sentry::Scope                            ();

use constant _OPTIONS => { reported_anywhere => 1, capture_site_stack => 1 };

# The way integrations capture an error the application did not handle
# (https://develop.sentry.dev/sdk/telemetry/errors/#exception-mechanism):
# with mechanism $type, handled false, once per isolation scope. An object
# living longer than a request may fail every request.
#
# %options: reported_anywhere, a capture in any scope counts (the program
# ends of it); capture_site_stack => 0, an exception of unknown throw gets
# no stack (code catching whatever fails, e.g. an event loop, has the same
# for every error, by which Sentry would group them all into one issue).
# Returns the id of the event, undef if nothing was sent.
sub capture ($class, $exception, $type, %options) {
  my @unknown = grep { !_OPTIONS->{$_} } sort keys %options;
  Carp::croak("Unknown option @unknown") if @unknown;
  my $isolation = Sentry::Scope->get_isolation_scope;
  return undef
    if Sentry::Internal::ReportedExceptions->is_reported($exception,
      $options{reported_anywhere} ? undef : $isolation);

  my $hint  = { mechanism => { type => $type, handled => !!0 } };
  my $scope = Sentry::Scope->get_current_scope;
  return $scope->capture_exception($exception, $hint)
    if $options{capture_site_stack} // 1;

  # By the client of these scopes, which captures it
  my $event = Sentry::Internal::Client::ExceptionEvent->new(
    core => Sentry::Internal::Client::Cores->of(Sentry::Scope->get_client),
    capture_site_stack => 0,
  )->event($exception, $hint);
  Sentry::Internal::ReportedExceptions->mark($exception, $isolation);
  return $scope->capture_event($event,
    { original_exception => $exception, $hint->%* });
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Unhandled - Internal: how integrations capture unhandled errors

=head1 SYNOPSIS

  Sentry::Internal::Unhandled->capture($error, 'auto.http.plack');

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
single entry for integrations capturing an error the application did not
handle: with mechanism of the given type and C<handled> false, unless it
was reported in the isolation scope in effect already (see
C<Sentry::Internal::ReportedExceptions>). Options: C<reported_anywhere>
and C<capture_site_stack>, see the code; others die.

=cut
