use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Fork              qw(in_child);
use Local::Mock              qw(stub);
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Process;
use Sentry::SDK;

describe 'Sentry::Internal::Process' => sub {
  describe 'id' => sub {
    it 'is the same in a process and another one in a forked child' => sub {
      my $id = Sentry::Internal::Process->id;
      my ($child, $of_parent) = in_child(sub {
        (Sentry::Internal::Process->id, Sentry::Internal::Process->owns($id));
      });

      is_deeply [
        Sentry::Internal::Process->id eq $id,
        Sentry::Internal::Process->owns($id),
        $child ne $id,
        $of_parent,
        ],
        [!!1, !!1, !!1, !!0];
    };

    # A pid alone could come back: the grandchild of a worker may get the
    # pid of a process that ended
    it 'differs in the child of a child' => sub {
      my $id  = Sentry::Internal::Process->id;
      my @ids = in_child(sub {
        my $child = Sentry::Internal::Process->id;
        in_child(sub { ($child, Sentry::Internal::Process->id) });
      });

      is_deeply [scalar keys %{ { map { ($_ => 1) } $id, @ids } }], [3];
    };

    it 'owns nothing undefined' => sub {
      is_deeply [Sentry::Internal::Process->owns(undef)], [!!0];
    };
  };

  describe 'detect_fork' => sub {
    it 'tells once in a forked child, never in the parent' => sub {
      Sentry::Internal::Process->detect_fork;
      my @child = in_child(sub {
        map { Sentry::Internal::Process->detect_fork } 1 .. 2;
      });

      is_deeply [Sentry::Internal::Process->detect_fork, @child],
        [!!0, !!1, !!0];
    };
  };

  describe 'register_reset' => sub {
    my @ran;
    before all => sub {
      my $reset = sub ($name) {
        sub { push @ran, $name }
      };
      Sentry::Internal::Process->register_reset(300, 'test: late',
        $reset->('late'));
      Sentry::Internal::Process->register_reset(-100, 'test: first',
        $reset->('first'));
      Sentry::Internal::Process->register_reset(-100, 'test: second',
        $reset->('second'));
      Sentry::Internal::Process->register_reset(300, 'test: late',
        $reset->('late, replaced'));
    };

    it 'runs the resets in a forked child once, by priority' => sub {
      @ran = ();
      my $child = in_child(sub {
        Sentry::Internal::Process->id for 1 .. 2;
        [grep { !/^test: broken/ } @ran];
      });

      is_deeply [$child, \@ran], [['first', 'second', 'late, replaced'], []];
    };

    it 'runs the others if one fails, and logs it' => sub {
      Sentry::Internal::Process->register_reset(-200, 'test: broken',
        sub { die "broken\n" });
      my $child = in_child(sub {
        my @logged;
        stub('Sentry::Internal::Logger', '_print',
          sub ($self, $line) { push @logged, $line });
        logger->set_debug(1);
        @ran = ();
        Sentry::Internal::Process->detect_fork;
        [\@ran, [grep {/broken/} @logged]];
      });
      Sentry::Internal::Process->register_reset(-200, 'test: broken',
        sub { });

      is_deeply $child,
        [
          ['first', 'second', 'late, replaced'],
          [
            '[Sentry::Process] ERROR: After the fork, test: broken failed: broken'
          ]
        ];
    };

    it 'checks resets when registered' => sub {
      my @errors = map {
        my @arguments = $_->@*;
        eval { Sentry::Internal::Process->register_reset(@arguments); 1 };
        $@ =~ s/ at .*//sr;
      } ['high', 'x', sub { }], [1, 'x', 'code'];

      is_deeply \@errors,
        [
          'The priority of the fork reset x is no integer',
          'The fork reset x is no code reference',
        ];
    };

    it 'has the resets of the SDK in this order' => sub {
      is_deeply [grep { !/^test:/ } Sentry::Internal::Process->resets],
        [
          'Sentry::Internal::Random',
          'Sentry::Internal::Runtime',
          'Sentry::Internal::Transport::State',
          'Sentry::Internal::Transport::Queue'
        ];
    };
  };

  describe 'per_process' => sub {
    my $built = 0;
    my $value = Sentry::Internal::Process->per_process(sub { ++$built });

    it 'builds the value once per process, when first asked for' => sub {
      $built = 0;
      $value->clear;
      my @parent = (0+ $built, $value->get, $value->get);
      my @child  = in_child(sub { ($value->get, $value->get) });

      is_deeply [@parent, @child, $value->get], [0, 1, 1, 2, 2, 1];
    };

    it "gives a forked child's what it inherited to let go of" => sub {
      my %released;
      my $handles = Sentry::Internal::Process->per_process(
        sub { { socket => 'of ' . Sentry::Internal::Process->id } },
        sub ($inherited) { %released = $inherited->%* }
      );
      my $parent = $handles->get->{socket};
      my $child  = in_child(sub {
        Sentry::Internal::Process->detect_fork;
        [\%released, $handles->get->{socket} ne $parent];
      });

      is_deeply [$child, \%released], [[{ socket => $parent }, !!1], {}];
    };

    it 'lets go of nothing a child never had' => sub {
      my $released = 0;
      my $unused   = Sentry::Internal::Process->per_process(sub { {} },
        sub ($inherited) { $released++ });

      is_deeply [
        in_child(sub { Sentry::Internal::Process->detect_fork; $released })
      ], [0];
    };

    # The parent's sockets go last; a reset sees the child's values
    it 'lets go of the inherited values after the resets' => sub {
      my @seen;
      my $value = Sentry::Internal::Process->per_process(
        sub { 'of ' . Sentry::Internal::Process->id },
        sub ($inherited) { push @seen, "let go $inherited" }
      );
      Sentry::Internal::Process->register_reset(
        -300,
        'test: reads the value',
        sub { push @seen, 'reset got ' . $value->get }
      );
      my $parent = $value->get;
      my $child
        = in_child(sub { Sentry::Internal::Process->detect_fork; [@seen] });
      Sentry::Internal::Process->register_reset(-300, 'test: reads the value',
        sub { });

      is_deeply [$child, \@seen],
        [
          [
            'reset got of ' . (Sentry::Internal::Process->id + 1),
            "let go $parent"
          ],
          []
        ];
    };
  };
};

runtests;
