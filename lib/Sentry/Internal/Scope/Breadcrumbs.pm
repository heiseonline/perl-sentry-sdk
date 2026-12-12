package Sentry::Internal::Scope::Breadcrumbs;
use Sentry::Internal::Base;

use Hash::Util::FieldHash    qw(fieldhash);
use Scalar::Util             qw(refaddr);
use Sentry::Internal::Clock  ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Try    qw(try_catch);
use Sentry::Internal::Value  qw(is_finite_number);

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/breadcrumbs/

# When each breadcrumb was added, across the scopes: they are merged in
# that order, never by timestamp, as the spec says. Keyed by the
# breadcrumb, which copies of a scope share; gone with it.
fieldhash my %Added;
my $Added = 0;

# Breadcrumbs added directly to a scope (e.g. in configure_scope) get the
# same treatment as those of Sentry::SDK->add_breadcrumb: before_breadcrumb
# may have to scrub personal data. None while the SDK is disabled, as the
# spec says. The oldest go once there are more than max_breadcrumbs.
sub add ($scope, $breadcrumb, $hint, $client) {
  return if !$client->is_active;
  my $options = $client->get_options;
  $breadcrumb
    = { timestamp => Sentry::Internal::Clock::now(), $breadcrumb->%* };

  # Seconds read from text as number: the JSON codecs would write a string
  my $timestamp = $breadcrumb->{timestamp};
  $breadcrumb->{timestamp} = 0+ $timestamp if is_finite_number($timestamp);

  if (my $before_breadcrumb = $options->{before_breadcrumb}) {
    $breadcrumb = try_catch(
      sub { $before_breadcrumb->($breadcrumb, $hint // {}) },
      sub ($error) {
        logger->error(
          "before_breadcrumb failed, dropping the breadcrumb: $error");
        return undef;
      }
    );
    return if !$breadcrumb;
  }

  # Fetched after the hook, which may have replaced them (clear_breadcrumbs)
  my $breadcrumbs = $scope->breadcrumbs;
  push $breadcrumbs->@*, $breadcrumb;
  $Added{$breadcrumb} = ++$Added;
  _keep_last($breadcrumbs, $options->{max_breadcrumbs});
  return;
}

# The breadcrumbs of other scopes, which clearing a scope hides from its
# events, by address
sub hidden (@breadcrumbs) {
  return { map { (refaddr $_ => $_) } @breadcrumbs };
}

# Those of all scopes, in the order they were added, without those hidden
sub merged ($scopes, $max) {
  my %hidden = map { $_->hidden_breadcrumbs->%* } $scopes->@*;
  my @breadcrumbs
    = map { $_->[1] }
    sort  { $a->[0] <=> $b->[0] }
    grep  { !$hidden{ refaddr $_->[1] } }
    map   { _ordered($_->breadcrumbs) } $scopes->@*;
  _keep_last(\@breadcrumbs, $max);
  return \@breadcrumbs;
}

# Pairs of sort key and breadcrumb. Breadcrumbs that were not added (e.g.
# given to new) stay behind their predecessor in the scope; without one,
# they come before the breadcrumbs of all scopes.
sub _ordered ($breadcrumbs) {
  my $added = 0;
  return map { [$added = $Added{$_} // $added, $_] } $breadcrumbs->@*;
}

sub _keep_last ($breadcrumbs, $max) {
  splice $breadcrumbs->@*, 0, $breadcrumbs->@* - $max
    if $breadcrumbs->@* > $max;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::Breadcrumbs - Internal: the breadcrumbs of scopes

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Adds
breadcrumbs to the list of a L<Sentry::Scope> and merges those of the
scopes in effect in the order they were added.

=head1 FUNCTIONS

=head2 add

  Sentry::Internal::Scope::Breadcrumbs::add($scope, $breadcrumb, $hint,
    $client);

Adds a breadcrumb to the scope as the options of the client say: not at all while it is
not active, after C<before_breadcrumb>, at most C<max_breadcrumbs>.

=head2 hidden

The addresses of breadcrumbs that L<Sentry::Scope/"clear_breadcrumbs">
hides.

=head2 merged

  my $breadcrumbs = Sentry::Internal::Scope::Breadcrumbs::merged(\@scopes, $max);

The breadcrumbs of the scopes in the order they were added, the last
C<$max> of them.

=cut
