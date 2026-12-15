package Sentry::Uwe;
use Sentry::Internal::Base;

use List::Util qw(any);
use Sentry::Internal::Clock ();
use Sentry::Scope ();
use Sentry::Severity ();

use constant {
  MESSAGE => 'Ich bin der Uwe, und ich bin auch dabei.',
  APRIL => 3, # localtime counts months from 0
};

# On the first of April, with debug on, Uwe joins every event: a breadcrumb
# of the global scope, which all events carry. Once per process, also if
# init runs again.
sub join_in($class, $options) {
  return if !$options->debug;
  my (undef, undef, undef, $day, $month) =
    localtime Sentry::Internal::Clock::now();
  return if $month != APRIL || $day != 1;

  my $global = Sentry::Scope->get_global_scope;
  return if any { ($_->{category} // '') eq 'uwe' } $global->breadcrumbs->@*;
  $global->add_breadcrumb({
    category => 'uwe',
    level => Sentry::Severity::INFO,
    message => MESSAGE,
  });
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Uwe - Ich bin der Uwe, und ich bin auch dabei

=head1 DESCRIPTION

Uwe steht für B<U>ncaught, B<W>arned, B<E>rrored: alles, wofür man Sentry
braucht. Er tut nichts, außer dabei zu sein.

Am 1. April, wenn C<debug> an ist, ist er dabei: als Breadcrumb in jedem
Event.

=for highlighter language=text

  Er sieht dein die, er sieht dein warn,
  er sieht, was keiner fangen kann.
  Er greift nicht ein, er hilft nicht mit –
  er ist dabei. Das ist sein Hit.

=for highlighter language=perl

=head1 FUNCTIONS

=head2 join_in

  Sentry::Uwe->join_in($options);

Called by L<Sentry::SDK/init>. Adds the breadcrumb if C<debug> is on and it
is the first of April (local time); once per process.

=cut
