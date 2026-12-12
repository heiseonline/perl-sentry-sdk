use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use IO::Select ();
use POSIX      ();
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::Internal::Event;
use Sentry::Internal::ItemType;
use Sentry::Internal::JSON qw(encode_json);
use Sentry::Internal::Transport::SenderProcess::Frame
  qw(BATCHED CONFIG DONE ENVELOPE FLUSH FLUSHED frame take_frames);
use Sentry::Internal::Transport::SenderProcess::Main;
use Sentry::Test::Server;
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);

# The sender process as a worker speaks to it, frame by frame: how it
# batches the logs and metrics it gets (Spec: telemetry/logs/#buffering)
# and accounts for them when something goes wrong

# Runs the sender in a child, which runs $before first (e.g. to make
# sending fail). Returns subs to write frames, to wait until the sender
# told something ([type, number]), and to end the socket, returning what
# it told (batched, done, flushed) and what it logged.
sub sender ($before = undef) {
  socketpair my $worker, my $theirs, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  pipe my $stderr, my $their_stderr or die "pipe: $!";
  my $pid = fork // die "fork: $!";
  if (!$pid) {
    close $worker;
    close $stderr;
    open STDIN,  '<&', $theirs       or POSIX::_exit(1);
    open STDERR, '>&', $their_stderr or POSIX::_exit(1);
    $before->() if $before;
    Sentry::Internal::Transport::SenderProcess::Main->run;
    POSIX::_exit(0);
  }
  close $theirs;
  close $their_stderr;
  my ($in, @told) = ('');
  my $read = sub ($wait) {
    IO::Select->new($worker)->can_read($wait) or return !!0;
    sysread($worker, $in, 65_536, length $in) or return !!0;
    push @told,
      map { [$_->[0], 0+ $_->[1]] }
      grep { $_->[0] =~ /\A[@{[BATCHED, DONE, FLUSHED]}]\z/ } take_frames(\$in);
    return !!1;
  };
  return (
    sub (@frames) {
      my $bytes = join '', @frames;
      syswrite($worker, $bytes) == length $bytes or die "syswrite: $!";
    },
    sub ($type, $number) {
      my $until = time + 10;
      $read->(1)
        until grep { $_->[0] eq $type && $_->[1] == $number } @told
        or time > $until;
      return;
    },
    sub {
      shutdown $worker, 1;
      waitpid $pid, 0;
      1 while $read->(0);
      local $/;
      return ([@told], scalar <$stderr>);
    },
  );
}

sub config ($sentry, %options) {
  return frame(
    CONFIG,
    encode_json({
      dsn                         => $sentry->dsn,
      sentry_client               => 'sentry.perl/test',
      http_timeout                => 2,
      transport_compression_level => 0,
      send_client_reports         => 0,
      shutdown_timeout            => 2,
      transport_queue_size        => 100,
      batch_flush_interval        => 30,
      %options,
    })
  );
}

sub logs (@bodies) {
  return Sentry::Envelope->new->add_item(
    Sentry::Envelope::Item->for_batch(
      Sentry::Internal::ItemType::LOG,
      [map { { body => $_ } } @bodies]
    )
  );
}

sub envelope ($envelope) { frame(ENVELOPE, $envelope->serialize) }

sub bodies ($sentry) { [map { $_->{body} } $sentry->logs->@*] }

sub discarded ($sentry) {
  return [map { $_->payload->{discarded_events}->@* }
    grep { $_->type eq 'client_report' }
    map { $_->items->@* } $sentry->envelopes->@*];
}

describe 'Sentry::Internal::Transport::SenderProcess::Main' => sub {

  # Its envelope is done once they are sent, not when they are batched:
  # the worker counts it as lost if the sender dies with the batch
  it 'tells an envelope batched, and done once its logs are sent' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($write, $wait_for, $end) = sender();
    $write->(config($sentry), envelope(logs('a')), frame(FLUSH, 1));
    my ($told, $logged) = $end->();

    is_deeply [$told, bodies($sentry), $logged],
      [[[BATCHED, 1], [DONE, 1], [FLUSHED, 1]], ['a'], ''];
  };

  # A worker before batching tells no batch_flush_interval
  it 'sends at once for a worker that tells no interval' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($write, $wait_for, $end) = sender();
    $write->(
      config($sentry, batch_flush_interval => undef),
      envelope(logs('old worker'))
    );
    my $arrived = $sentry->wait_until(sub { bodies($sentry)->@* }, 5);
    my ($told, $logged) = $end->();

    is_deeply [!!$arrived, $told, $logged],
      [!!1, [[BATCHED, 1], [DONE, 1]], ''];
  };

  # Failing on a message (here: an envelope before the configuration) must
  # not lose what waits in the batches
  it 'keeps the batch when handling a message fails' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($write, $wait_for, $end) = sender();
    $write->(envelope(logs('early')), config($sentry), frame(FLUSH, 1));
    $wait_for->(FLUSHED, 1);
    my ($told, $logged) = $end->();

    is_deeply [
      $told, bodies($sentry),
      scalar(() = $logged =~ /Handling a message failed/g)
      ],
      [[[DONE, 1], [FLUSHED, 1]], ['early'], 1];
  };

  it 'sends a full batch also if sending the rest of its envelope fails' =>
    sub {
      my $sentry = Sentry::Test::Server->start;
      my ($write, $wait_for, $end) = sender(sub {
        my $send = \&Sentry::Internal::Transport::Protocol::send;
        no warnings 'redefine';
        *Sentry::Internal::Transport::Protocol::send
        = sub ($self, $envelope, @rest) {
          die "no events today\n" if $envelope->has_event;
          return $send->($self, $envelope, @rest);
        };
      });
      my $mixed = logs(map {"log $_"} 1 .. 100);
      $mixed->add_item(Sentry::Internal::Event->from_hash({ message => 'x' })
        ->to_envelope_item);
      $write->(config($sentry), envelope($mixed));
      $sentry->wait_until(sub { bodies($sentry)->@* });
      my ($told, $logged) = $end->();

      is_deeply [
        $told, bodies($sentry),
        [$logged =~ /(Sending an envelope failed: no events today)/g]
      ],
      [
        [[DONE, 1]],
        [map {"log $_"} 1 .. 100],
        ['Sending an envelope failed: no events today']
      ];
    };

  # Spec: telemetry/client-reports, internal_sdk_error
  it 'counts items it cannot read as lost' => sub {
    my $sentry   = Sentry::Test::Server->start;
    my $envelope = logs('readable');
    $envelope->add_item(Sentry::Envelope::Item->new(
      type    => Sentry::Internal::ItemType::LOG,
      headers => { item_count => 2 },
      payload => '{"items": [',
    ));
    my ($write, $wait_for, $end) = sender();
    $write->(
      config($sentry, send_client_reports => 1),
      envelope($envelope), frame(FLUSH, 1)
    );
    $end->();

    is_deeply [
      bodies($sentry),
      [grep { $_->{category} eq 'log_item' } discarded($sentry)->@*]
      ],
      [
        ['readable'],
        [{
          reason   => 'internal_sdk_error',
          category => 'log_item',
          quantity => 2
        }]
      ];
  };

  # Its worker is gone: logged, as nobody is left to send a client report
  it 'drops what is left once shutdown_timeout passed, once' => sub {
    my $sentry = Sentry::Test::Server->start;
    $sentry->hold;
    my ($write, $wait_for, $end) = sender();
    $write->(
      config($sentry, shutdown_timeout => 0.5, http_timeout => 5),
      envelope(logs('late'))
    );
    $wait_for->(BATCHED, 1);
    $write->(envelope(Sentry::Envelope->new->add_item(
      Sentry::Internal::Event->from_hash({ message => 'slow' })
        ->to_envelope_item
    )));
    $sentry->wait_until(sub { $sentry->requests->@* });
    my (undef, $logged) = $end->();
    $sentry->release;

    is_deeply [
      [$logged =~ /(Dropping logs and metrics: shutdown_timeout passed)/g],
      bodies($sentry)
      ],
      [['Dropping logs and metrics: shutdown_timeout passed'], []];
  };
};

runtests;
