package Sentry::Internal::ScopeApi;
use Sentry::Internal::Base;

use Sentry::FeatureFlags ();
use Sentry::Scope        ();

# What Sentry::SDK's functions configuring the scopes in effect do beyond
# handing the call to one scope: which scope, whether at all, and the
# active span along with it

# The isolation scope: what applications configure belongs to the whole
# request (or job), not only to the innermost with_scope block. Not while
# the SDK is disabled, as the spec says.
sub configure ($class, $cb) {
  $cb->(Sentry::Scope->get_isolation_scope)
    if Sentry::Scope->get_client->is_active;
  return;
}

# Errors of the whole request get the flags, the active span those
# evaluated in it
# Spec: foundations/client/integrations/feature-flags/#tracking-feature-flag-evaluations
sub add_feature_flag ($class, $flag, $result) {
  $result = Sentry::FeatureFlags->checked($flag, $result) // return;
  Sentry::Scope->get_isolation_scope->add_feature_flag($flag, $result);
  my $span = Sentry::Scope->get_active_span;
  $span->set_flag($flag, $result) if $span;
  return;
}

sub ignore_current_request ($class) {
  my $span = Sentry::Scope->get_active_span or return;
  $span->root_span->ignore;
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::ScopeApi - Internal: what Sentry::SDK does with the scopes in effect

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
logic behind L<Sentry::SDK/"configure_scope">,
L<Sentry::SDK/"add_feature_flag"> and
L<Sentry::SDK/"ignore_current_request">.

=cut
