use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Capture::Tiny qw(capture_stderr);
use IO::Handle;
use POSIX                                   ();
use Sentry::Clock                           ();
use Sentry::Deadline                        ();
use Sentry::Transport::SenderProcess::Frame qw(DONE ENVELOPE take_frames);
use Sentry::Transport::SenderProcess::Main;
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);
use Test::More;
use Time::HiRes;

# A transport whose connection is due to be closed $closes_in seconds after
# the sender started serving: tells $log of each check, and when one closed
package Local::KeptConnection {
  use Sentry::Base -base;

  has closes_in => undef;
  has closes_at => undef;
  has log       => undef;

  sub start ($self) {
    $self->closes_at(Sentry::Clock::monotonic() + $self->closes_in)
      if defined $self->closes_in;
    print { $self->log } "started\n";
    return;
  }

  sub close_idle ($self) {
    my $now = Sentry::Clock::monotonic();
    my $due = defined $self->closes_at && $self->closes_at <= $now;
    printf { $self->log } "%s %.3f\n", $due ? 'closed' : 'checked',
      $now - ($self->closes_at // $now);
    $self->closes_at(undef) if $due;
    return;
  }

  sub shutdown_timeout ($self) { return 0 }
}

# What a sender process serving $transport did until its worker was gone
# $seconds after it started: one line per check of the connection, as
# 'closed' or 'checked' and the seconds past it being due
sub serve ($transport, $seconds) {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  pipe my $reader, my $writer or die "pipe: $!";
  $writer->autoflush;
  $transport->log($writer);

  my $pid = fork // die "fork: $!";
  if (!$pid) {
    close $worker;
    close $reader;
    $transport->start;
    Sentry::Transport::SenderProcess::Main->new(
      _socket    => $sender,
      _transport => $transport
    )->_serve;
    POSIX::_exit(0);
  }
  close $sender;
  close $writer;
  <$reader>;    # started
  Time::HiRes::sleep($seconds);
  close $worker;
  my @checks = map { chomp; [split / /] } <$reader>;
  waitpid $pid, 0;
  return \@checks;
}

subtest 'closes an unused connection when it is due' => sub {
  my $checks = serve(Local::KeptConnection->new(closes_in => 0.2), 0.6);

  my @closed = grep { $_->[0] eq 'closed' } @$checks;

  # select may wake a little early: one more check then, not a spin
  is_deeply [scalar @closed, @$checks < 5], [1, 1];
  cmp_ok $closed[0][1], '<', 0.3, 'not much later';
};

# Not waking up now and then, nor spinning
subtest 'waits for envelopes for good without a kept connection' => sub {
  is_deeply serve(Local::KeptConnection->new, 0.3), [];
};

# Past shutdown_timeout, after the worker is gone: nothing may be sent,
# and a client report could not be sent either
package Local::LateTransport {
  use Sentry::Base -base;

  has sent => sub { [] };

  sub send_now ($self, @args)       { push $self->sent->@*, 'envelope'; return }
  sub send_client_report ($self, @) { push $self->sent->@*, 'report'; return }
  sub throttled_until    ($self)    { return 0 }
  sub shutdown_timeout   ($self)    { return 0 }
}

subtest 'tells how many envelopes it dropped past shutdown_timeout' => sub {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $transport = Local::LateTransport->new;
  my $main      = Sentry::Transport::SenderProcess::Main->new(
    _socket       => $sender,
    _transport    => $transport,
    _socket_ended => Sentry::Deadline->after(0),
    _queue        =>
      [map { { type => ENVELOPE, payload => '{}', number => $_ } } 1 .. 2],
  );

  my $stderr = capture_stderr { $main->_serve };
  close $sender;
  my $told = do { local $/; <$worker> };

  is_deeply [$transport->sent, [take_frames(\$told)], $stderr],
    [
      [],
      [[DONE, 1], [DONE, 2]],
      "[Sentry::Transport::SenderProcess::Main] WARNING: Dropping 2 envelopes:"
      . " shutdown_timeout passed\n"
    ];
};

done_testing;
