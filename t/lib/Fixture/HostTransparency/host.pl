# What an application observes of itself, with or without the SDK: its
# exit status and what it prints (JSON on STDOUT, its messages on STDERR).
# Arguments: 1 with the SDK, 0 without, and the scenario:
#   api          $!, $? and $@ after each call of the SDK's API
#   die-errno    an uncaught die, $! set before the SDK was initialized
#   die-status   an uncaught die with $? set
#   die-object   an uncaught die of an object
#   exit         exit 4
#   end-exit     an uncaught die, END exits 7
#   end-status   an uncaught die, END sets $? to 9
#   end-sees     END prints $?, $! and $@ after an uncaught die, which the
#                SDK fails to send at exit
#   sig          %SIG inside a callback and a handler of wrapped DBI calls
#   no-warnings  a C warning in a wrapped DBI call, with and without
#                `no warnings`, also both on one line
#   dash-w       the same in a classic script, by $^W
#   input-line   the place of a die after reading a file and capturing
#   monitor      $!, $?, $@ and $. a job left, run by monitor, whose
#                check-ins the SDK fails to send
#   span-block   the same for a block run in a span
#   monitor-fails, span-block-fails  the same for a job that dies
#   named        the name of an anonymous Mojolicious route callback
#   sender       $!, $? and $@ after the calls of a FastCGI worker, whose
#                events go to its sender process, which a second init
#                with the same options takes over
#   plack-close, plack-cleanup  $! and $? of a PSGI server after it closed
#                the body, or ran the cleanup handlers, of a request the
#                middleware sends the events of then
#   mojo-psgi-close  the same for Mojolicious under a PSGI server, whose
#                closing of the body ends the request
#   cgiapp-run   $! and $? a run mode of CGI::Application left, after run
#                returned in a FastCGI worker, whose events go to its
#                sender process then
#   fcgi-accept  $! and $? after FCGI's Accept, which begins a request
#   callback-release  the same after guarded_callback releases a request,
#                as integrations do in a cleanup of the server (mod_perl's
#                in t/integration-mod-perl.t)
use strict;
use warnings;
use DBI;
use JSON::PP ();

my ($with_sdk, $scenario) = @ARGV;
my $json = JSON::PP->new->canonical;
my %seen;

# Nothing listens on it: sending fails, as perl reports in $!
sub closed_port {
  require IO::Socket::INET;
  my $socket = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1')
    or die "listen: $!";
  return $socket->sockport;
}

END {
  if ($scenario eq 'end-sees') {
    print $json->encode({ status => $?, errno => 0+ $!, error => $@ });
  }
  exit 7 if $scenario eq 'end-exit';
  $? = 9 if $scenario eq 'end-status';
}

my %options;
if ($with_sdk) {
  require Sentry::SDK;
  require Sentry::Transport::Memory;
  my $port = closed_port();
  ($!, $@) = (2, "earlier\n");    # e.g. a failed open, before init
  %options = (
    release => 'my-app@1',
    $scenario =~ /\A(?:end-sees|monitor|span-block|sender|plack|callback|cgiapp|fcgi|mojo)/
    ? (
      dsn                => "http://key\@127.0.0.1:$port/1",
      shutdown_timeout   => 1,
      traces_sample_rate => 1,

      # Hooks of the SDK's own run while it sends, e.g. reading a file
      before_send_span => sub {
        my ($span) = @_;
        open my $config, '<', __FILE__ or die $!;
        readline $config;
        eval { die "hook\n" };
        $! = 9;
        return $span;
      },
      )
    : (
      dsn       => 'https://key@example.com/1',
      transport => Sentry::Transport::Memory->new
    ),
  );
  Sentry::SDK->init({%options});
} else {
  ($!, $@) = (2, "earlier\n");
}

# The application sets them, calls the SDK and looks again
my %api = (
  capture_message   => sub { Sentry::SDK->capture_message('hello') },
  capture_exception => sub { Sentry::SDK->capture_exception($@) },
  add_breadcrumb    => sub { Sentry::SDK->add_breadcrumb({ message => 'b' }) },
  set_tag           => sub { Sentry::SDK->set_tag(t => 1) },
  start_span        => sub { Sentry::SDK->start_span({ name => 's' })->end },
  flush             => sub { Sentry::SDK->flush },
);
if ($scenario eq 'api') {
  for my $call (sort keys %api) {
    ($!, $?, $@) = (5, 256, "kept\n");
    $api{$call}->() if $with_sdk;
    $seen{$call} = [0+ $!, $?, $@];
  }
  print $json->encode(\%seen);
  exit;
}

if ($scenario eq 'sender') {
  if ($with_sdk) {
    require Sentry::Internal::Runtime;
    Sentry::Internal::Runtime->serves_requests('fastcgi');
  }
  my @calls = (
    [capture_message => sub { Sentry::SDK->capture_message('first') }],
    [init            => sub { Sentry::SDK->init({%options}) }],
    [again           => sub { Sentry::SDK->capture_message('second') }],
    [flush           => sub { Sentry::SDK->flush(1) }],
  );
  for my $call (@calls) {
    my ($name, $code) = @$call;
    ($!, $?, $@) = (5, 256, "kept\n");
    $code->() if $with_sdk;
    $seen{$name} = [0+ $!, $?, $@];
  }
  print $json->encode(\%seen);
  exit;
}

# The server sets them and looks again after its step
if (my ($step) = $scenario =~ /\Aplack-(close|cleanup)\z/) {
  require Plack::Middleware::SentrySDK if $with_sdk;
  my $app = sub {
    Sentry::SDK->capture_message('in the request') if $with_sdk;
    return [200, [], ['ok']];
  };
  $app = Plack::Middleware::SentrySDK->wrap($app) if $with_sdk;
  my $env = {
    REQUEST_METHOD    => 'GET',
    PATH_INFO         => '/',
    SERVER_NAME       => 'localhost',
    SERVER_PORT       => 80,
    'psgi.url_scheme' => 'http',
    $step eq 'cleanup'
    ? ('psgix.cleanup' => 1, 'psgix.cleanup.handlers' => [])
    : (),
  };
  my $body = $app->($env)->[2];
  ($!, $?) = (5, 256);
  if ($step eq 'close') {
    $body->close if ref $body ne 'ARRAY';
  } else {
    $_->($env) for $env->{'psgix.cleanup.handlers'}->@*;
  }
  print $json->encode({ seen => [0+ $!, $?] });
  exit;
}

if ($scenario eq 'mojo-psgi-close') {
  require Mojolicious;
  require Mojo::Server::PSGI;
  if ($with_sdk) {
    require Sentry::Internal::Runtime;
    Sentry::Internal::Runtime->serves_requests('psgi');
  }
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->plugin('SentrySDK') if $with_sdk;
  $app->routes->get(
    '/' => sub {
      Sentry::SDK->capture_message('in the request') if $with_sdk;
      shift->render(text => 'ok');
    }
  );
  my $psgi = Mojo::Server::PSGI->new(app => $app)->to_psgi_app;
  my $body = $psgi->({
    REQUEST_METHOD    => 'GET',
    PATH_INFO         => '/',
    SERVER_NAME       => 'localhost',
    SERVER_PORT       => 80,
    SERVER_PROTOCOL   => 'HTTP/1.1',
    'psgi.url_scheme' => 'http',
    'psgi.input'      => do { open my $in, '<', \''; $in },
  })->[2];
  1 while defined $body->getline;
  ($!, $?) = (5, 256);
  $body->close;
  print $json->encode({ seen => [0+ $!, $?] });
  exit;
}

if ($scenario eq 'cgiapp-run') {
  require Sentry::Internal::Runtime if $with_sdk;
  Sentry::Internal::Runtime->serves_requests('fastcgi') if $with_sdk;
  require CGI::Application;
  {
    package My::HostApp;
    our @ISA = ('CGI::Application');
    sub setup { shift->run_modes(start => 'start') }
    sub start {
      Sentry::SDK->capture_message('in the run mode') if $with_sdk;
      ($!, $?) = (5, 256);
      return 'ok';
    }
  }
  local $ENV{CGI_APP_RETURN_ONLY} = 1;
  local $ENV{REQUEST_METHOD}      = 'GET';
  My::HostApp->new->run;
  print $json->encode({ seen => [0+ $!, $?] });
  exit;
}

if ($scenario eq 'fcgi-accept') {
  require FCGI;
  open STDIN, '<', '/dev/null' or die "STDIN: $!";
  local $ENV{REQUEST_METHOD} = 'GET';
  my $request = FCGI::Request();
  ($!, $?) = (5, 256);
  my $status = $request->Accept;
  print $json->encode({ seen => [0+ $!, $?, $status] });
  exit;
}

if ($scenario eq 'callback-release') {
  my $release = sub { };
  if ($with_sdk) {
    require Sentry::Instrumentation;
    require Sentry::Instrumentation::Web::Request;
    require Sentry::Internal::Runtime;
    Sentry::Internal::Runtime->serves_requests('mod_perl');
    my $request;
    Sentry::Instrumentation::Web::Request->in_scopes(sub {
      $request = Sentry::Instrumentation::Web::Request->begin(name => 'GET /');
      Sentry::SDK->capture_message('in the request');
      $request->finish(200);
    });
    $release
      = sub {
      Sentry::Instrumentation::guarded_callback(sub { $request->release });
      };
  }
  ($!, $?) = (5, 256);
  $release->();
  print $json->encode({ seen => [0+ $!, $?] });
  exit;
}

sub same ($$) {
  my ($handler, $code) = @_;
  ref $handler && $handler == $code ? 1 : 0;
}

my $dbh
  = $scenario =~ /\A(?:sig|no-warnings|dash-w)\z/
  && DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 0, PrintError => 1 });
if ($scenario eq 'sig') {
  my $die = sub { };
  my $warn;
  $warn = sub {
    $seen{in_warn_handler}
      = [same($SIG{__DIE__}, $die), same($SIG{__WARN__}, $warn)];
  };
  local ($SIG{__DIE__}, $SIG{__WARN__}) = ($die, $warn);
  $dbh->{HandleError} = sub {
    $seen{in_callback}
      = [same($SIG{__DIE__}, $die), same($SIG{__WARN__}, $warn)];
    return 0;
  };
  $dbh->do('SELECT * FROM missing');
  print $json->encode(\%seen);
  exit;
}
if ($scenario eq 'no-warnings') {
  local $SIG{__WARN__} = sub { push $seen{warned}->@*, $_[0] };
  { no warnings; $dbh->selectall_arrayref('SELECT 1', { MaxRows => 'many' }) }
  $dbh->selectall_arrayref('SELECT 1', { MaxRows => 'many' });
  # Both on one line (one statement each, as #line tells perl), the second
  # time from the relays of the first
  for (1 .. 2) {
# line 1000
    { no warnings; $dbh->selectall_arrayref('SELECT 1', { MaxRows => 'many' }) }
# line 1000
    $dbh->selectall_arrayref('SELECT 1', { MaxRows => 'many' });
  }
  print $json->encode(\%seen);
  exit;
}

# A job leaves them for the application to check, also when it fails
my $job = sub (@) {
  open my $in, '<', __FILE__ or die $!;
  readline $in for 1 .. 3;
  ($!, $?, $@) = (5, 256, "job\n");
  die "job failed\n" if $scenario =~ /fails/;
  return $in;
};
my %blocks = (
  monitor      => sub { Sentry::SDK->monitor('nightly', $job) },
  'span-block' => sub { Sentry::SDK->start_span({ name => 'job' }, $job) },
);
if (my ($block) = $scenario =~ /\A(monitor|span-block)/) {
  my $run = sub { $with_sdk ? $blocks{$block}->() : $job->() };
  my $in  = $scenario =~ /fails/ ? eval { $run->() } : $run->();
  print $json->encode({ seen => [0+ $!, $?, $@, $.] });
  exit;
}

if ($scenario eq 'dash-w') {
  require Fixture::HostTransparency::Classic;
  print $json->encode({
    warned => Fixture::HostTransparency::Classic::warnings_by_dash_w($dbh) });
  exit;
}

# Perl names the line read last in messages
if ($scenario eq 'input-line') {
  open my $in, '<', __FILE__ or die $!;
  readline $in for 1 .. 2;
  Sentry::SDK->capture_exception('read') if $with_sdk;
  eval { die 'failed' };
  print $json->encode({ error => $@ });
  exit;
}

if ($scenario eq 'named') {
  require Mojolicious;
  require Mojo::UserAgent;
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->plugin('SentrySDK') if $with_sdk;
  my $cb = sub { $seen{name} = (caller 0)[3]; shift->render(text => 'ok') };
  $app->routes->get('/' => $cb);
  my $ua = Mojo::UserAgent->new;
  $ua->server->app($app);
  $ua->get('/');
  print $json->encode(\%seen);
  exit;
}

Sentry::SDK->capture_message('before') if $with_sdk;
$? = 3 << 8                            if $scenario eq 'die-status';
die bless({}, 'My::Exception')         if $scenario eq 'die-object';
exit 4                                 if $scenario eq 'exit';
die "failed\n";
