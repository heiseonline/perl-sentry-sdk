use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Test::More;

plan skip_all => 'set TEST_POD to enable this test (developer only!)'
  unless $ENV{TEST_POD} || $ENV{TEST_ALL};
plan skip_all => 'Test::Pod::Coverage 1.04+ required for this test!'
  unless eval 'use Test::Pod::Coverage 1.04; 1';

# all_pod_coverage_ok();

pod_coverage_ok('Sentry::SDK');
pod_coverage_ok('CGI::Application::Plugin::Sentry');
# Mojolicious is optional
pod_coverage_ok('Mojolicious::Plugin::SentrySDK') if eval {
  require Mojolicious;
  1;
};
pod_coverage_ok('Sentry::Scope');
pod_coverage_ok($_)
  for qw(
    Sentry::Attachment Sentry::Client Sentry::DSN Sentry::Envelope
    Sentry::Envelope::Item Sentry::Internal::Id Sentry::Internal::Id::Uuid
    Sentry::Logs Sentry::Metrics Sentry::Severity Sentry::Unit Sentry::Unit
    Sentry::Tracing::Span
  );
pod_coverage_ok($_)
  for qw(Sentry::Transport Sentry::Transport::Http Sentry::Transport::Memory);
pod_coverage_ok($_)
  for qw(
    Sentry::Internal::Clock Sentry::Internal::Random Sentry::Test
    Sentry::Test::Clock Sentry::Test::Ids Sentry::Test::Server
  );
pod_coverage_ok($_)
  for qw(
    Sentry::Integration::Base Sentry::Integration::DBI
    Sentry::Integration::FunctionsToTrace Sentry::Integration::Log4perl
    Sentry::Integration::Logging Sentry::Integration::LwpUserAgent
    Sentry::Integration::MojoIOLoop Sentry::Integration::MojoLog
    Sentry::Integration::MojoTemplate Sentry::Integration::MojoUserAgent
  );

done_testing;
