package Sentry::Internal::Tracing::PropagationTargets;
use Sentry::Internal::Base -base;

use List::Util qw(any);

# https://develop.sentry.dev/sdk/foundations/trace-propagation/#trace-propagation-targets
# The trace_propagation_targets: strings and regexes, undef for all URLs. A
# string matches URLs containing it, as the spec says; a strict match takes
# a regex.
has 'targets';

sub matches ($self, $url) {
  my $targets = $self->targets // return !!1;
  return !!any { ref $_ ? $url =~ $_ : index($url, $_) >= 0 } $targets->@*;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::PropagationTargets - Matches URLs against trace_propagation_targets

=head1 DESCRIPTION

Internal. See L<Sentry::SDK/"trace_propagation_targets">.

=cut
