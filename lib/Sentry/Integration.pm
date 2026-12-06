package Sentry::Integration;
use Sentry::Base;

use Sentry::Logger                        qw(logger);
use Sentry::Integration::Base             ();
use Sentry::Integration::CacheMemcached   ();
use Sentry::Integration::CGI              ();
use Sentry::Integration::CGIApplication   ();
use Sentry::Integration::FCGI             ();
use Sentry::Integration::FunctionsToTrace ();
use Sentry::Integration::ModPerl          ();
use Sentry::Integration::DBI              ();
use Sentry::Integration::DBIxClass        ();
use Sentry::Integration::MongoDB          ();
use Sentry::Integration::Elasticsearch    ();
use Sentry::Integration::NetLDAP          ();
use Sentry::Integration::DieHandler       ();
use Sentry::Integration::HiddenFrames     ();
use Sentry::Integration::Log4perl         ();
use Sentry::Integration::LwpUserAgent     ();
use Sentry::Integration::MojoIOLoop       ();
use Sentry::Integration::MojoLog          ();
use Sentry::Integration::MojoTemplate     ();
use Sentry::Integration::TemplateToolkit  ();
use Sentry::Integration::MojoUserAgent    ();
use Sentry::Integration::Redis            ();
use Sentry::Integration::Subprocess       ();
use Sentry::Integration::HttpTiny         ();
use Sentry::Integration::SoapLite         ();
use Sentry::Integration::NetFTP           ();
use Sentry::Integration::NetSMTP          ();
use Sentry::Integration::MIMELite         ();
use Sentry::Integration::HTMLTemplate     ();
use Sentry::Integration::HTMLTemplatePro  ();
use Sentry::Integration::LibXSLT          ();
use Sentry::Integration::ImageMagick      ();
use Sentry::Integration::NetAmazonS3      ();
use Sentry::Integration::AnyEvent         ();
use Sentry::Integration::AnyEventHTTP     ();
use Sentry::Integration::Future           ();
use Sentry::Integration::IOAsync          ();
use Sentry::Integration::Coro             ();
use Sentry::Integration::ArchiveZip       ();
use Sentry::Integration::NetApnsSimple    ();
use Sentry::Integration::NetServer        ();
use Sentry::Integration::GraphQLClient    ();

# Class names as `Package::` barewords: a misspelled or not loaded class is a
# compile-time error, unlike a quoted string
use warnings FATAL => 'bareword';
my @Default_integrations = (
  Sentry::Integration::DieHandler::,
  Sentry::Integration::HiddenFrames::,
  Sentry::Integration::DBI::,
  Sentry::Integration::DBIxClass::,
  Sentry::Integration::MongoDB::,
  Sentry::Integration::Elasticsearch::,
  Sentry::Integration::NetLDAP::,
  Sentry::Integration::Redis::,
  Sentry::Integration::CacheMemcached::,
  Sentry::Integration::MojoUserAgent::,
  Sentry::Integration::MojoTemplate::,
  Sentry::Integration::TemplateToolkit::,
  Sentry::Integration::LwpUserAgent::,
  Sentry::Integration::MojoIOLoop::,
  Sentry::Integration::CGIApplication::,
  Sentry::Integration::ModPerl::,
  Sentry::Integration::NetServer::,
  Sentry::Integration::FCGI::,
  Sentry::Integration::CGI::,
  Sentry::Integration::MojoLog::,
  Sentry::Integration::Log4perl::,
  Sentry::Integration::Subprocess::,
  Sentry::Integration::HttpTiny::,
  Sentry::Integration::SoapLite::,
  Sentry::Integration::NetFTP::,
  Sentry::Integration::NetSMTP::,
  Sentry::Integration::MIMELite::,
  Sentry::Integration::HTMLTemplate::,
  Sentry::Integration::HTMLTemplatePro::,
  Sentry::Integration::LibXSLT::,
  Sentry::Integration::ImageMagick::,
  Sentry::Integration::NetAmazonS3::,
  Sentry::Integration::AnyEvent::,
  Sentry::Integration::AnyEventHTTP::,
  Sentry::Integration::Future::,
  Sentry::Integration::IOAsync::,
  Sentry::Integration::Coro::,
  Sentry::Integration::ArchiveZip::,
  Sentry::Integration::NetApnsSimple::,
  Sentry::Integration::GraphQLClient::,
);

my %Installed;

# The integrations of the options: the defaults, each replaced by a custom
# instance of the same class (that is how integrations are configured), and
# the one tracing functions_to_trace, without the disabled ones
sub resolve ($package, $options) {
  my $custom = $options->{integrations} // [];
  my %disabled
    = map { ($_ => 1) } ($options->{disabled_integrations} // [])->@*;
  my %custom_by_class = map { (ref $_ => $_) } $custom->@*;
  _warn_about_unknown_disabled(\%disabled, keys %custom_by_class);

  my @defaults
    = ($options->{default_integrations} // 1)
    ? map { delete $custom_by_class{$_} // $_->new } @Default_integrations
    : ();

  my $functions = $options->{functions_to_trace} // [];
  return [
    grep { !$disabled{ ref $_ } } @defaults,
    (grep { $custom_by_class{ ref $_ } } $custom->@*),
    (
      $functions->@*
      ? Sentry::Integration::FunctionsToTrace->new(functions => $functions)
      : ()
    )
  ];
}

# A misspelt class would leave the integration on without notice. Once per
# name and process, as unknown options: CGI applications initialize per
# request.
{
  my %warned;

  sub _warn_about_unknown_disabled ($disabled, @custom_classes) {
    my %known = map { ($_ => 1) } @Default_integrations,
      Sentry::Integration::FunctionsToTrace::, @custom_classes;
    logger->warn(
          "Ignoring disabled integration $_: not an integration of the SDK or"
        . ' of the option integrations')
      for grep { !$known{$_} && !$warned{$_}++ } sort keys $disabled->%*;
    return;
  }
}

# Patches are process-wide and installed once per integration class (which
# options apply is decided per call by the current client); setup runs for
# every client
sub setup ($package, $integrations, $client = undef) {
  for my $integration ($integrations->@*) {
    $integration->setup_once     if !$Installed{ ref $integration }++;
    $integration->setup($client) if $client;
  }
  return;
}

# Those of $integrations overriding $method of Sentry::Integration::Base:
# the others would do nothing. The option integrations does not require
# Sentry::Integration::Base.
sub overriding ($package, $integrations, $method) {
  my $as_is = Sentry::Integration::Base->can($method);
  return [
    grep {
      my $own = $_->can($method);
      $own && $own != $as_is
    } $integrations->@*
  ];
}

# Those instrumenting something now, as the sdk metadata lists them
sub active ($package, $integrations) {
  return grep { !$_->can('is_active') || $_->is_active } $integrations->@*;
}

# Why the SDK got no DSN, if an integration of the options knows, e.g. that
# the server hides the environment
sub missing_dsn_hint ($package, $options) {
  my ($hint)
    = grep {defined}
    map { $_->missing_dsn_hint } $package->resolve($options)->@*;
  return $hint;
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
list of default integrations, combines it with the C<integrations>,
C<default_integrations> and C<disabled_integrations> options, installs each
integration class once per process and sets the integrations up for each
client. The options are
documented in L<Sentry::SDK/"integrations">, L<Sentry::SDK/"default_integrations"> and
L<Sentry::SDK/"disabled_integrations">; integrations are written with
L<Sentry::Integration::Base>. C<overriding> and C<active> select those
overriding a method of L<Sentry::Integration::Base> (e.g. C<process_event>)
and those instrumenting something.

=cut
