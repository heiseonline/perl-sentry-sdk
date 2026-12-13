use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture                      qw(stderr_of);
use Local::Scopes                       qw(fresh_scopes);
use Sentry::Client                      ();
use Sentry::Internal::Client::Cores     ();
use Sentry::Internal::Client::Hooks     ();
use Sentry::Internal::Client::Scheduler ();
use Sentry::SDK                         ();
use Sentry::Transport::Memory           ();

use constant {
  AFTER_INIT => Sentry::Internal::Client::Hooks::AFTER_INIT,
  FLUSH      => Sentry::Internal::Client::Hooks::FLUSH,
  CLOSE      => Sentry::Internal::Client::Hooks::CLOSE,
};

my $DSN = 'https://key@sentry.example.com/1';

sub core_of ($client) {
  return Sentry::Internal::Client::Cores->of($client);
}

sub new_client (%options) {
  return Sentry::Client->new(
    transport => Sentry::Transport::Memory->new,
    options   => { dsn => $DSN, %options }
  );
}

sub log_types ($transport) {
  return [map { [map { $_->type } $_->items->@*] } $transport->envelopes->@*];
}

describe 'Sentry::Internal::Client::Hooks' => sub {
  it
    'runs the hooks of an event in the order registered, with its arguments' =>
    sub {
      my @ran;
      my $hooks = Sentry::Internal::Client::Hooks->new;
      for my $name (qw(first second)) {
        $hooks->on(FLUSH, $name => sub (@args) { push @ran, [$name, @args] });
      }
      $hooks->on(CLOSE, other => sub { push @ran, ['other'] });
      $hooks->emit(FLUSH, 'arg');

      is_deeply \@ran, [['first', 'arg'], ['second', 'arg']];
    };

  it 'replaces a hook of the same name in its place' => sub {
    my $hooks = Sentry::Internal::Client::Hooks->new;
    $hooks->on(FLUSH, $_ => sub { }) for qw(a b);
    my $replaced;
    $hooks->on(FLUSH, a => sub { $replaced = 1 });
    $hooks->emit(FLUSH);

    is_deeply [[$hooks->names(FLUSH)], $replaced], [['a', 'b'], 1];
  };

# https://develop.sentry.dev/sdk/foundations/client/hooks/#callback-error-isolation
  it 'logs a hook that dies and runs the others' => sub {
    my $ran;
    my $hooks = Sentry::Internal::Client::Hooks->new;
    $hooks->on(FLUSH, broken => sub { die "boom\n" });
    $hooks->on(FLUSH, after  => sub { $ran = 1 });
    my $stderr = stderr_of { $hooks->emit(FLUSH) };

    is_deeply [$ran, $stderr],
      [1, "[Sentry] ERROR: The flush hook broken failed: boom\n"];
  };

  it 'dies on hook points it does not have' => sub {
    my $hooks = Sentry::Internal::Client::Hooks->new;

    is_deeply [
      map {
        eval { $_->(); 1 }
          ? undef
          : $@ =~ s/ at .*//sr
      } sub {
        $hooks->on(flsh => x => sub { });
      },
      sub { $hooks->emit('flsh') },
      sub { $hooks->on(FLUSH, x => 'no code') },
      ],
      [
        'No client hook point flsh',
        'No client hook point flsh',
        'The client hook x is no code reference'
      ];
  };
};

describe 'The hooks of a client' => sub {
  before each => sub { fresh_scopes() };

  it 'run after init made it, with the client in effect' => sub {
    my @seen;
    Sentry::Internal::Client::Hooks->on_every_client(
      AFTER_INIT,
      'Local::Test' => sub ($client) {
        push @seen, $client == Sentry::SDK->get_client;
      }
    );
    Sentry::SDK->init({
      dsn => $DSN, transport => Sentry::Transport::Memory->new });
    Sentry::SDK->close;
    Sentry::Internal::Client::Hooks->on_every_client(AFTER_INIT,
      'Local::Test');

    is_deeply \@seen, [!!1];
  };

  it 'send what is buffered at flush, within its deadline' => sub {
    my $client    = new_client();
    my $core      = core_of($client);
    my $transport = $core->transport;
    my @order;
    $core->hooks->on(FLUSH,
      'Local::Test' => sub { push @order, scalar $transport->envelopes->@* });
    Sentry::Scope->new(client => $client)
      ->capture_log({ level => 'info', body => 'buffered' });
    $client->flush;

    is_deeply [log_types($transport), \@order], [[['log']], [1]];
  };

  it 'keep flush going if one of them dies' => sub {
    my $client = new_client();
    my $core   = core_of($client);
    $core->hooks->on(FLUSH, 'Local::Broken' => sub { die "boom\n" });
    Sentry::Scope->new(client => $client)
      ->capture_log({ level => 'info', body => 'buffered' });
    my $flushed;
    my $stderr = stderr_of { $flushed = $client->flush };

    is_deeply [$flushed, log_types($core->transport), $stderr],
      [
        !!1, [['log']],
        "[Sentry] ERROR: The flush hook Local::Broken failed: boom\n"
      ];
  };

  it 'stop the release health of a client when it is closed' => sub {
    my $client = new_client(release => '1.0');
    my @order;
    core_of($client)
      ->hooks->on(CLOSE, 'Local::Test' => sub { push @order, 'closed' });
    $client->close;

    is_deeply [\@order, core_of($client)->start_session(Sentry::Scope->new)],
      [['closed'], undef];
  };
};

describe 'Sentry::Internal::Client::Scheduler' => sub {
  my ($client, $transport);

  before each => sub {
    fresh_scopes();
    $client    = new_client(batch_flush_interval => 5);
    $transport = core_of($client)->transport;
    Sentry::Scope->new(client => $client)
      ->capture_log({ level => 'info', body => 'buffered' });
  };

  after each => sub {
    Sentry::Internal::Client::Scheduler->register_loop('Local::Loop');
  };

  it 'sends logs and metrics when a request ends' => sub {
    core_of($client)->unit_of_work_ended;

    is_deeply log_types($transport), [['log']];
  };

  # Spec: telemetry/logs/#buffering
  it 'leaves them to their batch while a loop sends what is due' => sub {
    Sentry::Internal::Client::Scheduler->register_loop(
      'Local::Loop' => sub { !!1 });
    core_of($client)->unit_of_work_ended;
    my $while_waiting = log_types($transport);
    Sentry::Internal::Client::Scheduler->register_loop(
      'Local::Loop' => sub { !!0 });
    core_of($client)->unit_of_work_ended;

    is_deeply [$while_waiting, log_types($transport)], [[], [['log']]];
  };

  it 'has loops check what is due within batch_flush_interval' => sub {
    is_deeply [map { core_of($client)->due_check_interval($_) } 1, 10],
      [1, 5];
  };
};

runtests;
