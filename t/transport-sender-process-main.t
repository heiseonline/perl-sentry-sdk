use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use IO::Handle;
use POSIX ();
use Sentry::Transport::SenderProcess::Main;
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);
use Test::More;
use Time::HiRes;

# A transport keeping a connection that is due to be closed at closes_at:
# tells $log when it is closed
package Local::KeptConnection {
  use Sentry::Base -base;

  has closes_at => undef;
  has log       => undef;

  sub close_idle ($self, $now = Time::HiRes::time) {
    return if !defined $self->closes_at || $self->closes_at > $now;
    print { $self->log } Time::HiRes::time, "\n";
    $self->closes_at(undef);
    return;
  }

  sub shutdown_timeout ($self) { return 0 }
}

# Runs a sender process serving $transport until its worker is gone after
# $seconds; the times its connection was closed at
sub closed_while_serving ($transport, $seconds) {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  pipe my $reader, my $writer or die "pipe: $!";
  $writer->autoflush;
  $transport->log($writer);

  my $pid = fork // die "fork: $!";
  if (!$pid) {
    close $worker;
    Sentry::Transport::SenderProcess::Main->new(
      _socket    => $sender,
      _transport => $transport
    )->_serve;
    POSIX::_exit(0);
  }
  close $sender;
  close $writer;
  Time::HiRes::sleep($seconds);
  close $worker;
  waitpid $pid, 0;
  return [map { chomp; $_ } <$reader>];
}

subtest 'closes an unused connection when it is due, not later' => sub {
  my $due = Time::HiRes::time + 0.3;
  my $closed
    = closed_while_serving(Local::KeptConnection->new(closes_at => $due), 1.5);

  is_deeply [scalar @$closed, $closed->[0] >= $due, $closed->[0] < $due + 1],
    [1, 1, 1];
};

subtest 'waits for envelopes for good without a kept connection' => sub {
  is_deeply closed_while_serving(Local::KeptConnection->new, 0.3), [];
};

done_testing;
