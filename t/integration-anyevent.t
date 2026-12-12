use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Mock   qw(stub);
use Local::Scopes qw(fresh_scopes);
# The pure-Perl loop unless a test running this one picks another backend
BEGIN {
  $ENV{PERL_ANYEVENT_MODEL} //= 'Perl';

  # Its checks wrap callbacks themselves
  delete $ENV{PERL_ANYEVENT_STRICT};
}

BEGIN {
  eval { require AnyEvent; 1 } or plan skip_all => 'AnyEvent not installed';
}

use AnyEvent;
use AnyEvent::DNS;
use AnyEvent::Handle;
use AnyEvent::Socket qw(parse_address tcp_connect tcp_server);
use POSIX            qw(_exit);
use Sentry::Client;
use Sentry::Integration::AnyEvent;
use Sentry::Instrumentation::Patcher;
use Scalar::Util qw(weaken);
use Sentry::Scope;

my $integration;

sub with_client () {
  fresh_scopes();
  $integration = Sentry::Integration::AnyEvent->new(send_due_interval => 0.1);
  Sentry::Scope->get_global_scope->set_client(
    Sentry::Client->new(options => { integrations => [$integration] }));
  return;
}
with_client();
$integration->setup_once;

# The tag "unit" of the isolation scope in effect, e.g. in a callback
sub unit () { Sentry::Scope->get_isolation_scope->tags->{unit} // 'process' }

sub in_unit ($name, $code) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {
    $scope->set_tag(unit => $name);
    return $code->();
  });
}

# Runs the loop until $cv is sent, at most 5 seconds
sub wait_for ($cv) {
  my $timeout = AE::timer 5, 0, sub { $cv->croak('timeout') };
  return $cv->recv;
}

# Registers a callback via $register in the unit "registered" and returns
# the units it ran in, and the one in effect afterwards
sub seen_by_callback ($register) {
  my $done = AE::cv;
  my @seen;
  my $guard = in_unit(
    registered => sub {
      $register->(sub (@) { push @seen, unit; $done->send });
    }
  );
  wait_for($done);
  return [@seen, unit];
}

describe "Sentry::Integration::AnyEvent with $ENV{PERL_ANYEVENT_MODEL}" => sub {
  before each => sub { with_client() };

  describe 'runs callbacks in the scopes they were registered in' => sub {
    my %watchers = (
      'AnyEvent->timer' =>
        sub ($cb) { AnyEvent->timer(after => 0, cb => $cb) },
      'AE::timer'      => sub ($cb) { AE::timer 0, 0, $cb },
      'AnyEvent->idle' => sub ($cb) { AnyEvent->idle(cb => $cb) },
      'AE::idle'       => sub ($cb) { AE::idle $cb },
      'AnyEvent->io'   => sub ($cb) {
        pipe my $reader, my $writer or die $!;
        syswrite $writer, 'x';
        return [
          AnyEvent->io(fh => $reader, poll => 'r', cb => $cb), $reader,
          $writer
        ];
      },
      'AE::io' => sub ($cb) {
        pipe my $reader, my $writer or die $!;
        syswrite $writer, 'x';
        return [(AE::io $reader, 0, $cb), $reader, $writer];
      },
      'AnyEvent->signal' => sub ($cb) {
        my $w = AnyEvent->signal(signal => 'USR1', cb => $cb);
        kill USR1 => $$;
        return $w;
      },
      'AE::signal' => sub ($cb) {
        my $w = AE::signal USR1 => $cb;
        kill USR1 => $$;
        return $w;
      },
      'AnyEvent->child' => sub ($cb) {
        my $pid = fork // die $!;
        _exit(0) if !$pid;
        return AnyEvent->child(pid => $pid, cb => $cb);
      },
      'AE::child' => sub ($cb) {
        my $pid = fork // die $!;
        _exit(0) if !$pid;
        return AE::child $pid, $cb;
      },
      'AE::postpone' => sub ($cb) {
        AE::postpone { $cb->() };
        undef;
      },
    );

    for my $name (sort keys %watchers) {
      it $name => sub {
        is_deeply seen_by_callback($watchers{$name}),
          [qw(registered process)];
      };
    }
  };

  # Backends without signal watchers inherit AnyEvent::Base's signal, which
  # sets up the signal pipe on its first call and then replaces itself
  it 'sets up the signal handling of AnyEvent::Base once' => sub {
    my @installed = map {
      my $w = AnyEvent->signal(signal => 'USR2', cb => sub { });
      AnyEvent::Base->can('signal');
    } 1 .. 2;

    is $installed[1], $installed[0];
  };

  it 'keeps postponed callbacks apart, which run from one timer' => sub {
    my $done = AE::cv;
    my @seen;
    $done->begin for 1 .. 2;
    in_unit(
      $_ => sub {
        AE::postpone { push @seen, unit; $done->end }
      }
    ) for qw(first second);
    wait_for($done);
    is_deeply \@seen, [qw(first second)];
  };

  describe 'condition variables' => sub {
    # Each registers $cb on a condvar and returns how to call it
    my %callbacks = (
      'AnyEvent->condvar(cb => ...)' => sub ($cb) {
        my $cv = AnyEvent->condvar(cb => $cb);
        return sub { $cv->send };
      },
      'AE::cv' => sub ($cb) {
        my $cv = AE::cv { $cb->() };
        return sub { $cv->send };
      },
      '$cv->cb' => sub ($cb) {
        my $cv = AE::cv;
        $cv->cb($cb);
        return sub { $cv->send };
      },
      '$cv->begin' => sub ($cb) {
        my $cv = AE::cv;
        $cv->begin($cb);
        return sub { $cv->end };
      },
    );

    for my $name (sort keys %callbacks) {
      it "runs the callback of $name in the scopes it was given in" => sub {
        my @seen;
        my $record = sub (@) { push @seen, unit };
        my $call
          = in_unit(registered => sub { $callbacks{$name}->($record) });
        in_unit(sender => $call);
        is_deeply \@seen, ['registered'];
      };
    }

    it 'returns the callback the application set' => sub {
      my $cb = sub { };
      my $cv = AE::cv;
      $cv->cb($cb);
      my $from_constructor = AnyEvent->condvar(cb => $cb);
      is_deeply [$cv->cb, $from_constructor->cb, (AE::cv \&$cb)->cb],
        [$cb, $cb, $cb];
    };
  };

  it 'passes the arguments of callbacks unchanged' => sub {
    my $pid = fork // die $!;
    _exit(3) if !$pid;

    my $done = AE::cv;
    my $w    = in_unit(
      registered => sub {
        AnyEvent->child(
          pid => $pid,
          cb  => sub (@args) { $done->send(@args) }
        );
      }
    );
    is_deeply [wait_for($done)], [$pid, 3 << 8];
  };

  it 'lets exceptions of callbacks through unchanged' => sub {
    my $error  = bless {}, 'My::Error';
    my $caught = AE::cv;

    # EV reports them to $EV::DIED, the pure-Perl loop dies out of recv
    no warnings 'once';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local $EV::DIED = sub { $caught->send($@) };
    my $w = in_unit(
      registered => sub {
        AE::timer 0, 0, sub { die $error }
      }
    );

    is eval { wait_for($caught) } // $@, $error;
  };

  describe 'AnyEvent::Handle and AnyEvent::Socket' => sub {
    my ($server, $port, @connections);

    before all => sub {
      $server = tcp_server '127.0.0.1', undef, sub ($fh, @) {
        push @connections, $fh;
        syswrite $fh, "one\ntwo\n";
      }, sub ($fh, $host, $p) { $port = $p; 8 };
    };

    # Its watchers would keep an EV loop running
    after all => sub {
      undef $server;
      @connections = ();
    };

    it 'runs the callbacks of tcp_connect in the scopes of their call' =>
      sub {
        my $done = AE::cv;
        my @seen;
        for my $name (qw(first second)) {
          $done->begin;
          in_unit(
            $name => sub {
              tcp_connect '127.0.0.1', $port,
              sub (@) { push @seen, unit; $done->end };
            }
          );
        }
        wait_for($done);
        is_deeply [sort @seen], [qw(first second)];
      };

    it 'runs each read callback in the scopes it was pushed in' => sub {
      my $connected = AE::cv;
      tcp_connect '127.0.0.1', $port, sub ($fh, @) { $connected->send($fh) };
      my $handle = AnyEvent::Handle->new(fh => wait_for($connected));

      my $done = AE::cv;
      my @seen;
      for my $name (qw(first second)) {
        $done->begin;
        in_unit(
          $name => sub {
            $handle->push_read(line =>
                sub ($, $line, @) { push @seen, [unit, $line]; $done->end });
          }
        );
      }
      wait_for($done);
      is_deeply \@seen, [[qw(first one)], [qw(second two)]];
    };

    it 'runs the callbacks of the constructor and setters in their scopes' =>
      sub {
        my $connected = AE::cv;
        tcp_connect '127.0.0.1', $port, sub ($fh, @) { $connected->send($fh) };
        my $fh = wait_for($connected);

        my $done = AE::cv;
        my @seen;
        my $on_eof = sub ($handle) { push @seen, ['eof', unit]; $done->send };
        my $handle = in_unit(
          constructed => sub {
            AnyEvent::Handle->new(
              fh       => $fh,
              on_error => sub (@) { $done->send },
              on_read  => sub ($handle) {
                push @seen, ['read', unit, $handle->{rbuf}];
                $handle->{rbuf} = '';
                shutdown $connections[-1], 1;
              },
            );
          }
        );
        my $returned = in_unit(set => sub { $handle->on_eof($on_eof) });
        wait_for($done);

        is_deeply [\@seen, $returned],
        [[['read', 'constructed', "one\ntwo\n"], [qw(eof set)]], $on_eof];
      };
  };

  it 'runs the callbacks of DNS requests in the scopes they were sent in' =>
    sub {
      my $resolver = AnyEvent::DNS->new(
        server  => [parse_address('127.0.0.1')],
        timeout => [5]
      );
      my @seen;
      in_unit(
        $_ => sub {
          $resolver->request({ rd => 1, qd => [['example.com', 'a']] },
            sub (@) { push @seen, unit });
        }
      ) for qw(first second);

      # The replies, as the resolver's socket watcher would read them (the
      # loop never runs, so nothing else answers)
      $resolver->_feed(AnyEvent::DNS::dns_pack(
        { id => $_, qr => 1, rc => 0, qd => [['example.com', 'a', 'in']] }
      ))
      for sort { $a <=> $b } keys $resolver->{id}->%*;
      is_deeply [sort @seen], [qw(first second)];
    };

  it 'keeps no scopes in watchers AnyEvent creates for itself' => sub {
    pipe my $reader, my $writer or die $!;
    my ($scope, $resolver, $handle);
    in_unit(
      first => sub {
        weaken($scope = Sentry::Scope->get_isolation_scope);
        $resolver
          = AnyEvent::DNS->new(server => [parse_address('127.0.0.1')]);
        $handle = AnyEvent::Handle->new(fh => $reader, timeout => 30);
      }
    );
    is $scope, undef;
  };

  it 'sends what is due while the loop waits' => sub {
    my $send_due
      = stub('Sentry::Internal::Client::Core', 'send_due', sub (@) { !!0 });
    my $done = AE::cv;
    my $wait = AE::timer 0.35, 0, sub { $done->send };
    wait_for($done);
    cmp_ok scalar $send_due->calls->@*, '>=', 2;
  };

  # The timer is driven by hand: real loop time makes the count depend on
  # the machine
  it
    'arms its check after the shorter of its interval and batch_flush_interval'
    => sub {
      my (@delays, $fire);
      my $new_timer = sub ($after, $interval, $cb) {
        push @delays, $after;
        $fire = $cb;
        return;
      };
      my $send_due
      = stub('Sentry::Internal::Client::Core', 'send_due', sub (@) { !!0 });
      my $client_with = sub ($interval) {
        Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
          options => { batch_flush_interval => $interval }
        ));
      };

      $client_with->(0.5);
      Sentry::Integration::AnyEvent::check_due_after(5, $new_timer);
      $fire->();
      $client_with->(10);
      $fire->();
      with_client();

      is_deeply [\@delays, scalar $send_due->calls->@*], [[0.5, 0.5, 5], 2];
    };

  if ($ENV{PERL_ANYEVENT_MODEL} eq 'EV') {
    # Its loop ends once the application's watchers are gone
    it 'keeps no EV loop running' => sub {
      my $started = AE::now;
      my $last    = AE::timer 0.2, 0, sub { };

      # Stops a loop kept running, without keeping it running itself
      my $stop = AE::timer 2, 0, sub { EV::break(EV::BREAK_ALL()) };
      $stop->keepalive(0);
      EV::run();
      cmp_ok AE::now - $started, '<', 1;
    };
  }

  it 'binds nothing without a client' => sub {
    Sentry::Scope->get_global_scope->set_client(undef);
    my $done = AE::cv;
    my @seen;
    $done->begin for 1 .. 2;
    in_unit(
      $_ => sub {
        AE::postpone { push @seen, unit; $done->end }
      }
    ) for qw(first second);
    wait_for($done);
    is_deeply \@seen, [qw(process process)];
  };
};

runtests;
