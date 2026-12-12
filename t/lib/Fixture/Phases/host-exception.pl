# An application's exception through instrumented layers: a PSGI
# application, served by the SDK's middleware, whose query fails. Prints
# as JSON what the application's die handler, CGI::Carp or
# Plack::Middleware::StackTrace saw. Arguments: 1 with the SDK, 0
# without, and the scenario: uncaught, caught, cgi-carp or stacktrace.
use strict;
use warnings;
BEGIN {
  if ($ARGV[1] eq 'cgi-carp') { require CGI::Carp; CGI::Carp->import }
}
use DBI;
use JSON::PP ();

my ($with_sdk, $scenario) = @ARGV;
my $json = JSON::PP->new->canonical;
my $dbh  = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
  { RaiseError => 1, PrintError => 0 });
$dbh->{HandleError} = sub { die "query failed\n" } if $scenario eq 'cgi-carp';

my $app = sub { $dbh->do('SELECT * FROM missing'); [200, [], []] };
if ($with_sdk) {
  require Sentry::SDK;
  require Sentry::Transport::Memory;
  require Plack::Middleware::SentrySDK;
  Sentry::SDK->init({
    dsn                => 'https://key@example.com/1',
    transport          => Sentry::Transport::Memory->new,
    traces_sample_rate => 1,
  });
  $app = Plack::Middleware::SentrySDK->wrap($app);
}
my $env = {
  REQUEST_METHOD    => 'GET',
  PATH_INFO         => '/',
  SCRIPT_NAME       => '',
  SERVER_NAME       => 'localhost',
  SERVER_PORT       => 80,
  SERVER_PROTOCOL   => 'HTTP/1.1',
  'psgi.url_scheme' => 'http',
  'psgi.errors'     => \*STDERR,
};

if ($scenario eq 'stacktrace') {
  require Plack::Middleware::StackTrace;
  Plack::Middleware::StackTrace->wrap($app, no_print_errors => 1)->($env);
  print $json->encode({ trace => $env->{'plack.stacktrace.text'} });
  exit;
}

# CGI::Carp stamps what ends the program, on STDERR
$app->($env) if $scenario eq 'cgi-carp';

my @seen;
$SIG{__DIE__} = sub { push @seen, { message => "$_[0]", in_eval => $^S } };
END { print $json->encode({ seen => \@seen }) if @seen }
if ($scenario eq 'caught') {
  eval { $app->($env); 1 };
  exit;
}
$app->($env);
