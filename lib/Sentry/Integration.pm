package Sentry::Integration;
use Sentry::Base;

use Sentry::Scope                        ();
use Sentry::Integration::CacheMemcached  ();
use Sentry::Integration::CGIApplication  ();
use Sentry::Integration::FCGI            ();
use Sentry::Integration::ModPerl         ();
use Sentry::Integration::DBI             ();
use Sentry::Integration::DieHandler      ();
use Sentry::Integration::Log4perl        ();
use Sentry::Integration::LwpUserAgent    ();
use Sentry::Integration::MojoIOLoop      ();
use Sentry::Integration::MojoLog         ();
use Sentry::Integration::MojoTemplate    ();
use Sentry::Integration::TemplateToolkit ();
use Sentry::Integration::MojoUserAgent   ();
use Sentry::Integration::Redis           ();

# Class names as `Package::` barewords: a misspelled or not loaded class is a
# compile-time error, unlike a quoted string
use warnings FATAL => 'bareword';
my @Default_integrations = (
  Sentry::Integration::DieHandler::,
  Sentry::Integration::DBI::,
  Sentry::Integration::Redis::,
  Sentry::Integration::CacheMemcached::,
  Sentry::Integration::MojoUserAgent::,
  Sentry::Integration::MojoTemplate::,
  Sentry::Integration::TemplateToolkit::,
  Sentry::Integration::LwpUserAgent::,
  Sentry::Integration::MojoIOLoop::,
  Sentry::Integration::CGIApplication::,
  Sentry::Integration::ModPerl::,
  Sentry::Integration::FCGI::,
  Sentry::Integration::MojoLog::,
  Sentry::Integration::Log4perl::,
);

my %Installed;

# The integrations a client uses: the defaults, each replaced by a custom
# instance of the same class (that is how integrations are configured)
sub resolve ($package, $custom = [], $with_defaults = 1) {
  my %custom_by_class = map { (ref $_ => $_) } $custom->@*;
  my @defaults
    = $with_defaults
    ? map { delete $custom_by_class{$_} // $_->new } @Default_integrations
    : ();

  return [@defaults, grep { $custom_by_class{ ref $_ } } $custom->@*];
}

# Patches are process-wide and installed once per integration class.
# Which options apply is decided per call by the current client.
sub setup ($package, $integrations) {
  for my $integration ($integrations->@*) {
    next if $Installed{ ref $integration }++;

    $integration->setup_once(Sentry::Scope->can('add_global_event_processor'));
  }
  return;
}

# For tests
sub reset_installed ($package) {
  %Installed = ();
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration - Internal: the integrations a client uses

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Holds the
list of default integrations, combines it with the C<integrations> option
and installs each integration class once per process. The options are
documented in L<Sentry::SDK/"integrations"> and
L<Sentry::SDK/"default_integrations">; integrations are written with
L<Sentry::Integration::Base>.

=cut
