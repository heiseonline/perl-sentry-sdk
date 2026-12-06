package Local::SenderProcess;
use Sentry::Internal::Base;

use Exporter qw(import);
use IO::Select;
use Local::Mock qw(spy);
use Local::Spec ();
use Local::Wait qw(wait_until);
use Sentry::Envelope;
use Sentry::Internal::Runtime;
use Sentry::SDK;
use Sentry::Internal::Transport::ClientReports;
use Sentry::Internal::Transport::Protocol;
use Sentry::Internal::Transport::SenderProcess;
use Sentry::Internal::Transport::State;
use Time::HiRes;

our @EXPORT_OK = qw(
  describe_sender_process
  discarded
  dsn
  event
  kill_sender
  running_sender
  sender
  sender_options
  sent
  started
  stopped_sender
  timed
  unwritable_event
);
our %EXPORT_TAGS = (all => \@EXPORT_OK);

# What the tests of Sentry::Internal::Transport::SenderProcess share

# More than the socket's buffers take (see _SOCKET_BUFFER)
use constant _UNWRITABLE_SIZE => 2**24;

# Senders stopped by stopped_sender: one left stopped by a failing example
# would never see its socket end, and keep the harness's STDERR open
my @Stopped;

my $Losses;    # the calls of record_lost

# The outermost group, whose examples start with no sender and runtime of
# an earlier one
sub describe_sender_process ($code) {
  Local::Spec::describe(
    'Sentry::Internal::Transport::SenderProcess' => sub {
      Local::Spec::before(
        each => sub {
          $Losses
            = spy('Sentry::Internal::Transport::Protocol', 'record_lost');
          Sentry::Internal::Transport::SenderProcess->reset_all;
          Sentry::Internal::Transport::State->reset_all;
          Sentry::Internal::Runtime->reset;
        }
      );
      Local::Spec::after(
        each => sub {
          kill 'CONT', splice @Stopped;
          Sentry::Internal::Transport::SenderProcess->reset_all;
          Sentry::Internal::Runtime->reset;
          Sentry::SDK->init({});
        }
      );
      $code->();
    }
  );
  return;
}

sub dsn ($sentry) {
  return 'http://key@127.0.0.1:' . $sentry->port . '/1';
}

# The messages (else the item types) of what Sentry got, once it answered
# all of it
sub sent ($sentry) {
  return [map { /"message":"([^"]+)"/ ? $1 : /"type":"(\w+)"/ ? $1 : '?' }
      $sentry->requests->@*];
}

# How long $cb took, and what it returned
sub timed ($cb) {
  my $start  = Time::HiRes::time;
  my @result = $cb->();
  return (Time::HiRes::time - $start, @result);
}

sub sender () {
  return Sentry::SDK->get_client->transport->_sender_process;
}

# The envelopes the transport counted as lost since the example started
# (Sentry::Internal::Transport::Protocol's record_lost), as discarded events; client
# reports are off (see sender_options)
sub discarded () {
  my $reports = Sentry::Internal::Transport::ClientReports->new;
  $reports->record_envelope($_->@[1, 2]) for $Losses->calls->@*;
  return $reports->discarded_events;
}

# The pid of the sender, once it told it is ready
sub started ($sender) {
  return wait_until(sub { $sender->_poll; $sender->_child }, 5)
    || die "The sender did not start\n";
}

# Kills the sender and waits until the socket tells it ended, as the
# transport finds out next. It tells nothing else meanwhile.
sub kill_sender ($sender) {
  kill 'KILL', $sender->_child;
  IO::Select->new($sender->_socket)->can_read(5)
    or die "The killed sender's socket stays open\n";
  return;
}

# Uncompressed: what the socket's buffers take is known by size
sub sender_options ($sentry, %options) {
  return {
    dsn                         => dsn($sentry),
    send_client_reports         => 0,
    transport_compression_level => 0,
    %options,
  };
}

# A client with a sender that is ready and has nothing to do; returns its
# transport and the sender
sub running_sender ($sentry, %options) {
  Sentry::SDK->init(sender_options($sentry, %options));
  my $transport = Sentry::SDK->get_client->transport;
  my $sender    = $transport->_sender_process(1);
  $transport->send_envelope(Sentry::Envelope->new);
  wait_until(
    sub {
      $sender->_poll;
      $sender->_child && !$sender->_inflight->@*;
    },
    5
  ) or die "The sender did not get ready\n";
  return ($transport, $sender);
}

# Like running_sender, but the sender reads nothing: what the socket's
# buffers do not take stays unwritten
sub stopped_sender ($sentry, %options) {
  my ($transport, $sender) = running_sender($sentry, %options);
  push @Stopped, $sender->_child;
  kill 'STOP', $sender->_child;
  return ($transport, $sender);
}

# An envelope with an event of $message, $size bytes bigger
sub event ($message, $size = 0) {
  return Sentry::Envelope->new->add_item(Sentry::Envelope::Item->new(
    type    => 'event',
    payload => { message => $message, extra => { x => 'x' x $size } }
  ));
}

# One a stopped sender's socket does not take, whose frame stays unwritten
sub unwritable_event ($message) {
  return event($message, _UNWRITABLE_SIZE);
}

1;
