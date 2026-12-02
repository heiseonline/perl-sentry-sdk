use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Base;

use Local::HttpServer;
use Test::More;

# Mojolicious is optional: an application without it must be able to use
# the SDK, and the SDK must not load it into applications that don't
my $Application = <<'PERL';
unshift @INC, sub ($hook, $file) {
  die "Can't locate $file (hidden)\n" if $file =~ m{\A(?:Mojo|Mojolicious|ojo)[/.]};
};
require Sentry::SDK;
require Sentry::Integration::MojoIOLoop;
require Sentry::Integration::MojoTemplate;
require Sentry::Integration::MojoUserAgent;
require Sentry::Transport::Sender::Mojo;
Sentry::SDK->init({ dsn => $ARGV[0] });
Sentry::SDK->capture_message('without Mojolicious');
print join ',', sort grep {m{\AMojo}} keys %INC;
PERL

my $server
  = Local::HttpServer->start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
my $dsn = 'http://key@127.0.0.1:' . $server->port . '/1';

open my $child, '-|', $^X, (map {"-I$_"} grep { !ref } @INC),
  '-Mfeature=signatures', '-M-warnings=experimental::signatures', '-e',
  $Application, $dsn
  or die "Cannot run perl: $!";
my $loaded = do { local $/ = undef; readline $child };
close $child;
my ($request) = $server->requests->@*;

is_deeply [$?, $loaded, $request =~ /without Mojolicious/ ? 1 : 0], [0, '', 1];

done_testing;
