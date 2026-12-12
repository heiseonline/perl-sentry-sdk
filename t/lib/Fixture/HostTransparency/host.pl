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
#   named        the name of an anonymous Mojolicious route callback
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

if ($with_sdk) {
  require Sentry::SDK;
  require Sentry::Transport::Memory;
  my $port = closed_port();
  ($!, $@) = (2, "earlier\n");    # e.g. a failed open, before init
  Sentry::SDK->init({
    release => 'my-app@1',
    $scenario eq 'end-sees'
    ? (dsn => "http://key\@127.0.0.1:$port/1", shutdown_timeout => 1)
    : (
      dsn       => 'https://key@example.com/1',
      transport => Sentry::Transport::Memory->new
    ),
  });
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
