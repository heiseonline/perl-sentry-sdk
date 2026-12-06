use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::Internal::Deadline;
use Sentry::Internal::Runtime;
use Sentry::SDK;
use Sentry::Test::Server;
use Sentry::Internal::Transport::Delivery::Mojo;
use Sentry::Internal::Transport::SenderProcess;
use Sentry::Internal::Transport::State;

# The protocol is the same whichever way an envelope takes to Sentry: what
# Sentry rate-limits is dropped, counted, and reported to Sentry, by the
# application, by a sender process and in the background of Mojo::IOLoop
# alike. Each way gets the same story; only how the envelopes leave
# differs.

my $Has_mojolicious = eval { require Mojolicious; require Mojo::IOLoop; 1 };

# Runs $cb inside a running loop, on a tick after the delivery has seen it
# iterating
sub in_loop ($cb) {
  my @result;
  Mojo::IOLoop->next_tick(sub {
    Sentry::Internal::Transport::Delivery::Mojo->loop_iterates;
    @result = $cb->();
    Mojo::IOLoop->stop;
  });
  Mojo::IOLoop->start;
  return @result;
}

# Message => requests pending in the background of the loop once captured,
# or whether a sender process got it
my (%In_background, %Sender_process);

# How each way captures: in the test's process, a worker's sender process,
# the loop
my %capture = (
  'the application' =>
    sub ($message) { Sentry::SDK->capture_message($message) },
  'a sender process' => sub ($message) {
    Sentry::SDK->capture_message($message);
    my $process = Sentry::SDK->get_client->transport->_sender_process;
    $Sender_process{$message} = !!($process && $process->is_running);
  },
  'Mojo::IOLoop' => sub ($message) {
    ($In_background{$message}) = in_loop(sub {
      Sentry::SDK->capture_message($message);
      Sentry::Internal::Transport::Delivery::Mojo::_pending();
    });

    # The rate limit applies once its response came
    Sentry::Internal::Transport::Delivery::Mojo->flush(
      Sentry::Internal::Deadline->after(5));
  },
);

my %setup = (
  'the application'  => sub { Sentry::Internal::Runtime->reset },
  'a sender process' => sub {
    Sentry::Internal::Runtime->reset;
    Sentry::Internal::Runtime->serves_requests(
      Sentry::Internal::Runtime::FASTCGI);
  },
  'Mojo::IOLoop' => sub { Sentry::Internal::Runtime->reset },
);

for my $way ('the application', 'a sender process', 'Mojo::IOLoop') {
  next if $way eq 'Mojo::IOLoop' && !$Has_mojolicious;
  describe "Sending by $way" => sub {
    my $server;

    before each => sub {
      %In_background = %Sender_process = ();
      Sentry::Internal::Transport::State->reset_all;
      Sentry::Internal::Transport::SenderProcess->reset_all;
      Sentry::Internal::Transport::Delivery::Mojo->reset_process_state
        if $Has_mojolicious;
      $setup{$way}->();
      $server = Sentry::Test::Server->start;
      Sentry::SDK->init({ dsn => $server->dsn, http_timeout => 10 });
    };

    after each => sub {
      Sentry::SDK->init;
      Sentry::Internal::Transport::SenderProcess->reset_all;
      Sentry::Internal::Runtime->reset;
      $server->stop;
    };

    it 'drops what Sentry rate-limits and reports it' => sub {
      $server->respond_with(
        status  => 429,
        headers => { 'X-Sentry-Rate-Limits' => '60:error:key' }
      );
      stderr_of {
        $capture{$way}->('limited');
        $capture{$way}->('dropped');
        Sentry::SDK->flush(5);
      };
      $server->wait_until(sub {
        grep { $_->type eq 'client_report' }
        map { $_->items->@* } $server->envelopes->@*;
      });

      my ($report)
        = grep { $_->type eq 'client_report' }
        map { $_->items->@* } $server->envelopes->@*;
      is_deeply [
        [map { $_->{message} } $server->events->@*],
        $report && $report->payload->{discarded_events},
        \%In_background,
        \%Sender_process
        ],
        [
          ['limited'],
          [{
            reason   => 'ratelimit_backoff',
            category => 'error',
            quantity => 1
          }],
          $way eq 'Mojo::IOLoop'     ? { limited => 1,   dropped => 0 }   : {},
          $way eq 'a sender process' ? { limited => !!1, dropped => !!1 } : {},
        ];
    };

    # The SDK's own requests are no requests of the application: a failed
    # one becomes no HTTPClientError, which would go to the Sentry that
    # failed
    it 'sends nothing more when Sentry fails' => sub {
      $server->respond_with(status => 500);
      my $stderr = stderr_of {
        $capture{$way}->('failed');
        Sentry::SDK->flush(5);
      };
      Sentry::SDK->init;    # the sender process ends, what it held is sent

      # The client reports count the failed event
      is_deeply [
        [
          grep { $_ ne 'client_report' }
          map { $_->type } map { $_->items->@* } $server->envelopes->@*
        ],
        scalar(() = $stderr =~ /Sentry rejected event/g),
        ],
        [['event'], 1];
    };
  };
}

runtests;
