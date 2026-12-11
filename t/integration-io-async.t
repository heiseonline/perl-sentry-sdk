use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require IO::Async::Loop; 1 }
    or plan skip_all => 'IO::Async not installed';
}

use IO::Async::Listener;
use IO::Async::Loop;
use IO::Async::Loop::Poll;
use IO::Async::Process;
use IO::Async::Stream;
use IO::Async::Timer::Countdown;
use Local::Event qw(message_event);
use Local::Match qw(is_matching of_type timestamp);
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;

# With the default integrations, as an application gets them
my $sentry = Sentry::Test->start;
my $loop   = IO::Async::Loop->new;

# Library code creating a notifier of its own, e.g. on its first use
package Net::Async::Example {
  use Sentry::Internal::Base;

  sub start_timer ($class, $loop, $seen) {
    my $timer = IO::Async::Timer::Countdown->new(
      delay     => 0,
      on_expire => sub (@) { push $seen->@*, main::unit() }
    );
    $loop->add($timer->start);
    return $timer;
  }
}

# A stream implementing its event by a method
package Local::Stream {
  use Sentry::Internal::Base;
  use parent -norequire, 'IO::Async::Stream';

  sub configure ($self, %params) {
    $self->{seen} = delete $params{seen} if exists $params{seen};
    return $self->SUPER::configure(%params);
  }

  sub on_read ($self, $buffer, $eof) {
    push $self->{seen}->@*, main::unit();
    $$buffer = '';
    return 0;
  }
}

# A loop class of its own, with a method of its own
package Local::Loop {
  use Sentry::Internal::Base;
  use parent -norequire, 'IO::Async::Loop::Poll';

  sub later ($self, @args) { return $self->SUPER::later(@args) }
}

# The tag "unit" of the isolation scope in effect, e.g. in a callback
sub unit () { Sentry::Scope->get_isolation_scope->tags->{unit} // 'process' }

sub in_unit ($name, $code) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {
    $scope->set_tag(unit => $name);
    return $code->();
  });
}

# Runs the loop until $count callbacks were seen, at most 5 seconds. In
# short slices: Perl defers signal handlers, so a SIGCHLD arriving just
# before the loop blocks is passed on to it only when it wakes up.
sub run_until ($seen, $count) {
  my $timeout = $loop->delay_future(after => 5);
  $loop->loop_once(0.1) while $seen->@* < $count && !$timeout->is_ready;
  $timeout->cancel;
  return;
}

# Registers a callback via $register in the unit "registered" and returns
# the units it ran in, and the one in effect afterwards
sub seen_by_callback ($register) {
  my @seen;
  my $keep = in_unit(
    registered => sub {
      $register->(sub (@) { push @seen, unit });
    }
  );
  run_until(\@seen, 1);
  return [@seen, unit];
}

sub readable_pipe () {
  pipe my $reader, my $writer or die $!;
  syswrite $writer, "line\n";
  return ($reader, $writer);
}

describe 'Sentry::Integration::IOAsync with ' . ref $loop => sub {
  before each => sub { $sentry->reset };

  describe
    'runs callbacks given to the loop in the scopes they were given in' => sub {
      my %callbacks = (
        watch_time => sub ($cb) { $loop->watch_time(after => 0, code => $cb) },
        watch_idle =>
        sub ($cb) { $loop->watch_idle(when => 'later', code => $cb) },
        later    => sub ($cb) { $loop->later($cb) },
        watch_io => sub ($cb) {
          my ($reader, $writer) = readable_pipe;
          $loop->watch_io(
            handle        => $reader,
            on_read_ready => sub {
              $loop->unwatch_io(handle => $reader, on_read_ready => 1);
              $cb->();
            }
          );
          return [$reader, $writer];
        },
        watch_signal => sub ($cb) {
          $loop->watch_signal(
            USR2 => sub { $loop->unwatch_signal('USR2'); $cb->() });
          kill USR2 => $$;
          return;
        },
        attach_signal => sub ($cb) {
          my $id;
          $id = $loop->attach_signal(
            USR1 => sub { $loop->detach_signal(USR1 => $id); $cb->() });
          kill USR1 => $$;
          return $id;
        },
        watch_process => sub ($cb) {
          my $pid = fork // die $!;
          POSIX::_exit(0) if !$pid;
          $loop->watch_process($pid => $cb);
          return;
        },
        spawn_child => sub ($cb) {
          $loop->spawn_child(code => sub {0}, on_exit => $cb);
        },
        run_process => sub ($cb) {
          $loop->run_process(code => sub {0}, capture => ['exitcode'])
          ->on_done($cb);
        },
        run_child => sub ($cb) {
          $loop->run_child(code => sub {0}, on_finish => $cb);
        },
        'open_process with stdout handlers' => sub ($cb) {
          my $done;
          $loop->open_process(
            code   => sub { print "x\n"; 0 },
            stdout => {
              on_read =>
              sub ($s, $buffer, $eof) { $cb->() if !$done++; $$buffer = ''; 0 }
            },
            on_finish => sub { },
          );
        },
        delay_future => sub ($cb) {
          $loop->delay_future(after => 0)->on_done($cb);
        },
      );

      for my $name (sort keys %callbacks) {
        it $name => sub {
          is_deeply seen_by_callback($callbacks{$name}),
          [qw(registered process)];
        };
      }

      it 'listen and connect' => sub {
        my @seen;
        my @keep;
        in_unit(
          server => sub {
            my $listening = $loop->listen(
              addr => {
                family   => 'inet',
                socktype => 'stream',
                ip       => '127.0.0.1',
                port     => 0
              },
              on_stream => sub ($stream) {
                push @keep, $stream;
                push @seen, [accepted => unit];
              },
            );
            push @keep, $listening->on_done(sub ($listener) {
              my $port = $listener->read_handle->sockport;
              in_unit(
                client => sub {
                  $loop->connect(
                    addr => {
                      family   => 'inet',
                      socktype => 'stream',
                      ip       => '127.0.0.1',
                      port     => $port
                    },
                    on_stream => sub ($stream) {
                      push @keep, $stream;
                      push @seen, [connected => unit];
                    },
                    on_connect_error => sub { die "@_" },
                  );
                }
              );
            });
          }
        );
        run_until(\@seen, 2);

        is_deeply [sort { $a->[0] cmp $b->[0] } @seen],
        [[accepted => 'server'], [connected => 'client']];
      };
    };

  describe
    'runs the event handlers of notifiers in the scopes they were created in'
    => sub {
      it 'configured callbacks' => sub {
        is_deeply seen_by_callback(sub ($cb) {
          my $timer
          = IO::Async::Timer::Countdown->new(delay => 0, on_expire => $cb);
          $loop->add($timer->start);
          return $timer;
        }),
        [qw(registered process)];
      };

      it 'callbacks configured later, in the scopes they were configured in' =>
      sub {
        my $timer = in_unit(
          created => sub {
            IO::Async::Timer::Countdown->new(delay => 0, on_expire => sub { });
          }
        );
        is_deeply seen_by_callback(sub ($cb) {
          $timer->configure(on_expire => $cb);
          $loop->add($timer->start);
          return $timer;
        }),
        [qw(registered process)];
      };

      it 'callbacks in hashes of parameters' => sub {
        is_deeply seen_by_callback(sub ($cb) {
          my $done;
          my $process = IO::Async::Process->new(
            code   => sub { print "x\n"; 0 },
            stdout => {
              on_read =>
              sub ($s, $buffer, $eof) { $cb->() if !$done++; $$buffer = ''; 0 }
            },
            on_finish => sub { },
          );
          $loop->add($process);
          return $process;
        }),
        [qw(registered process)];
      };

      it 'callbacks configured on streams IO::Async created' => sub {
        my @seen;
        my @keep;
        in_unit(
          server => sub {
            my $listening = $loop->listen(
              addr => {
                family   => 'inet',
                socktype => 'stream',
                ip       => '127.0.0.1',
                port     => 0
              },
              on_stream => sub ($stream) {
                push @keep, $stream;
                $stream->configure(
                  on_read => sub ($s, $buffer, $eof) {
                    push @seen, unit;
                    $$buffer = '';
                    return 0;
                  }
                );
                $loop->add($stream);
              },
            );
            push @keep, $listening->on_done(sub ($listener) {
              my $port = $listener->read_handle->sockport;
              push @keep,
              $loop->connect(
                addr => {
                  family   => 'inet',
                  socktype => 'stream',
                  ip       => '127.0.0.1',
                  port     => $port
                }
              )->on_done(sub ($socket) {
                syswrite $socket, "x\n";
              });
            });
          }
        );
        run_until(\@seen, 1);

        is_deeply [@seen, unit], [qw(server process)];
      };

      it 'methods of a subclass' => sub {
        my @seen;
        my ($reader, $writer) = readable_pipe;
        in_unit(
          registered => sub {
            $loop->add(
              Local::Stream->new(read_handle => $reader, seen => \@seen));
          }
        );
        run_until(\@seen, 1);

        is_deeply [@seen, unit], [qw(registered process)];
      };

      it 'not those of notifiers that library code creates for itself' => sub {
        my @seen;
        my $timer
        = in_unit(
          registered => sub { Net::Async::Example->start_timer($loop, \@seen) }
        );
        run_until(\@seen, 1);

        is_deeply \@seen, ['process'];
      };
    };

  it 'patches loop classes created after the SDK was initialized' => sub {
    my $own_loop = Local::Loop->new;
    my @seen;
    in_unit(
      registered => sub {
        $own_loop->later(sub { push @seen, unit });
      }
    );
    $own_loop->loop_once(0) while !@seen;

    is_deeply [@seen, unit], [qw(registered process)];
  };

  it 'keeps parallel units of work apart' => sub {
    my @seen;
    for my $name (qw(a b)) {
      in_unit(
        $name => sub {
          $loop->later(sub {
            Sentry::SDK->add_breadcrumb({ message => "$name ran" });
            Sentry::SDK->capture_message("$name done");
            push @seen, unit;
          });
        }
      );
    }
    run_until(\@seen, 2);

    is_matching $sentry->events, [
      map {
        message_event(
          message     => "$_ done",
          tags        => { unit => $_ },
          modules     => of_type('HASH'),
          breadcrumbs =>
            { values => [{ message => "$_ ran", timestamp => timestamp() }] },
        )
      } qw(a b)
    ];
  };
};

runtests;
