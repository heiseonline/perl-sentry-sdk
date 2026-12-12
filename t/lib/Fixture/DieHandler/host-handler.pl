# What the application's die handler sees of an exception, with or
# without the SDK: the message, $^S and the whole stack (caller), as JSON
# on STDOUT. Arguments: 1 with the SDK, 0 without, and the scenario:
# string, object, xs (an XS function's own error), dbi (an error of a
# method the SDK wraps), uncaught, cgi-carp (CGI::Carp's die called by the
# application), cgi-carp-xs (its handler called by perl) or mojolicious.
use strict;
use warnings;
BEGIN {
  if ($ARGV[1] =~ /\Acgi-carp/) {
    require CGI::Carp;
    CGI::Carp->import('fatalsToBrowser');
  }
}
use DBI;
use JSON::PP ();
use POSIX    ();

my ($with_sdk, $scenario) = @ARGV;
my $json = JSON::PP->new->canonical;

my @seen;
sub stack {
  my @frames;
  while (my @frame = caller(1 + @frames)) {
    $frame[10] = $frame[10] ? { %{ $frame[10] } } : undef;
    push @frames, [map { defined && /^-?\d+$/ ? 0 + $_ : $_ } @frame];
  }
  return \@frames;
}
# CGI::Carp's handler is the application's there
$SIG{__DIE__} = sub {
  push @seen,
    { message => ref $_[0] || $_[0], in_eval => $^S, stack => stack() };
} if $scenario !~ /\Acgi-carp/;
END { print $json->encode({ seen => \@seen }) if @seen }

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
  { RaiseError => 1, PrintError => 0 });

if ($with_sdk) {
  require Sentry::SDK;
  require Sentry::Transport::Memory;
  Sentry::SDK->init({
    dsn       => 'https://key@example.com/1',
    transport => Sentry::Transport::Memory->new,
  });
}

my $exception = bless {}, 'My::Exception';
my %fails = (
  string => sub { die 'failed' },
  object => sub { die $exception },
  xs     => sub { POSIX::floor() },
  dbi    => sub { $dbh->do('SELECT * FROM missing') },
);

# Mojolicious's own handler makes a Mojo::Exception of the string
if ($scenario eq 'mojolicious') {
  require Mojolicious;
  require Mojo::UserAgent;
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->plugin('SentrySDK') if $with_sdk;
  $app->routes->get('/' => sub { $fails{string}->() });
  my $caught;
  $app->helper(
    'reply.exception' => sub {
      my ($c, $e) = @_;
      $caught = $e;
      $c->render(text => 'failed', status => 500);
    }
  );
  my $ua = Mojo::UserAgent->new;
  $ua->server->app($app);
  $ua->get('/');
  @seen = ();
  print $json->encode({
    class   => ref $caught,
    message => $caught->message,
    line    => $caught->line,
    places  => [map { [@{$_}[0 .. 2]] } @{ $caught->frames }],
  });
  exit;
}

if ($scenario eq 'uncaught' || $scenario eq 'cgi-carp') {
  sub uncaught { $fails{string}->() }
  uncaught();
}
$fails{xs}->() if $scenario eq 'cgi-carp-xs';
eval { $fails{$scenario}->(); 1 };
