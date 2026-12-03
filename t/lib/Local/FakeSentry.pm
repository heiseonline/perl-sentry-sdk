package Local::FakeSentry;
use Sentry::Base -base;

use File::Temp qw(tempfile);
use Mock::Sentry::Sender;
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Server::Daemon;
use Mojolicious;
use POSIX ();
use Time::HiRes;

# A Sentry for tests of real servers, in a child process: keeps connections
# alive like Sentry does and records each envelope with the client port of
# its connection, so that a test can tell which connection sent what.

has [qw(port _pid _file)];

# Only the process that started it stops it, not its forked children
has '_owner';

# Seconds before the response to an envelope: sub ($envelope) {...}
has delay => sub {
  sub ($envelope) {0}
};

sub start ($class, %args) {
  my $self = $class->new(%args, _owner => $$);
  my (undef, $file) = tempfile(UNLINK => 1);
  $self->_file($file);

  my $daemon = Mojo::Server::Daemon->new(
    listen => ['http://127.0.0.1'],
    silent => 1,
    app    => $self->_app,
  )->start;
  $self->port($daemon->ports->[0]);

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {

    # A test that never stops the server does not leave it behind
    Mojo::IOLoop->timer(120 => sub { POSIX::_exit(0) });
    Mojo::IOLoop->start;
    POSIX::_exit(0);
  }
  $self->_pid($pid);

  # The parent must not accept connections of the child
  $daemon->stop;
  return $self;
}

sub dsn ($self) {
  return 'http://key@127.0.0.1:' . $self->port . '/1';
}

sub _app ($self) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  my $delay = $self->delay;
  my $file  = $self->_file;
  $app->routes->post('/api/1/envelope/')->to(
    cb => sub ($c) {
      my $envelope = Mock::Sentry::Sender::parse_envelope($c->req->body);
      my $record
        = encode_json({ port => $c->tx->remote_port, envelope => $envelope });

      # One write per line: several connections may be served at once
      open my $fh, '>>', $file or die "$file: $!";
      syswrite $fh, "$record\n";
      close $fh;

      $c->inactivity_timeout(0);
      Mojo::IOLoop->timer(
        $delay->($envelope) => sub { $c->render(text => '') });
    }
  );
  return $app;
}

# What it got so far: [{ port => ..., envelope => ... }, ...]
sub received ($self) {
  open my $fh, '<', $self->_file or die $self->_file . ": $!";
  return [map { decode_json($_) } <$fh>];
}

# Waits until $done->(received) is true, at most $timeout seconds
sub wait_for ($self, $done, $timeout = 10) {
  my $until = Time::HiRes::time + $timeout;
  while (1) {
    my $received = $self->received;
    return $received if $done->($received) || Time::HiRes::time > $until;
    Time::HiRes::sleep(0.1);
  }
}

sub stop ($self) {
  my $pid = $self->_pid or return;
  return if $self->_owner != $$;
  kill 'TERM', $pid;
  waitpid $pid, 0;
  $self->_pid(undef);
  return;
}

sub DESTROY ($self) {
  $self->stop;
  return;
}

1;
