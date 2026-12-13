use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::HttpServer;
use Mock::Sentry::Delivery;
use Test::More;

# Mojolicious is optional: an application without it must be able to use
# the SDK, and the SDK must not load it into applications that don't
my $Application = <<'PERL';
unshift @INC, sub ($hook, $file) {
  die "Can't locate $file (hidden)\n" if $file =~ m{\A(?:Mojo|Mojolicious|ojo)[/.]};
} if $ARGV[1];
require Sentry::SDK;
require CGI::Application::Plugin::Sentry;
require Sentry::Integration::MojoIOLoop;
require Sentry::Integration::MojoTemplate;
require Sentry::Integration::MojoUserAgent;
require Sentry::Internal::Transport::Delivery::Mojo;
Sentry::SDK->init({ dsn => $ARGV[0], traces_sample_rate => 1 });
Sentry::SDK->capture_message('without Mojolicious');
Sentry::SDK->flush;
print join ',', sort grep {m{\A(?:Mojo|Mojolicious|ojo)[/.]}} keys %INC;
PERL

sub run_application($hide_mojolicious) {
  my $server = Local::HttpServer->start(Local::HttpServer->ok);
  my $dsn = 'http://key@127.0.0.1:' . $server->port . '/1';

  open my $child,
    '-|',
    $^X,
    (map { "-I$_" } grep { !ref } @INC),
    '-Mfeature=signatures',
    '-M-warnings=experimental::signatures',
    '-e',
    $Application,
    $dsn,
    $hide_mojolicious or die "Cannot run perl: $!";
  my $loaded = do {
    local $/ = undef;
    readline $child;
  };
  close $child;
  my ($request) = $server->requests->@*;
  my ($body) = $request =~ /\r\n\r\n(.*)\z/s;

  return [
    $?,
    $loaded,
    Mock::Sentry::Delivery::parse_envelope($body)->{items}[0]{payload}{message},
  ];
}

is_deeply run_application(1),
  [0, '', 'without Mojolicious'],
  'works without Mojolicious';

SKIP: {
  skip 'Mojolicious is not installed', 1 if !eval {
    require Mojolicious;
    1;
  };
  is_deeply run_application(0),
    [0, '', 'without Mojolicious'],
    'loads none of Mojolicious if it is installed';
}

done_testing;
