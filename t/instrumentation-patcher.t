use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Instrumentation::Patcher qw(when_loaded);

# Local::Spec exports its own around()
sub patch_around {
  Sentry::Instrumentation::Patcher::around(@_);
}
use Fixture::InstrumentationPatcher ();
use Local::Capture qw(stderr_of);
use Local::Scopes qw(fresh_scopes);
use List::Util ();
use POSIX ();
use Sentry::Scope ();
use Sentry::SDK ();
use Sentry::Internal::Stacktrace ();
use Sub::Util ();
use Sentry::Transport::Memory ();
use Sentry::Internal::Process ();

{
  package My::Counter;
  use Sentry::Internal::Base -base;

  has count => (is => 'rw', default => 0);

  sub increment($self, $by = 1) {
    $self->count($self->count + $by);
    return wantarray ? ('list', $self->count) : $self->count;
  }
}

{
  # Like Redis: its commands call a dispatcher, which croaks
  package My::Client;
  use Sentry::Internal::Base -base;
  use Carp qw(croak);

  sub command($self) {
    return $self->dispatch;
  }
  sub dispatch($self) {
    croak 'failed';
  }

  # Applications subclass it: Carp trusts their calls of its methods
  package My::SubClient;
  use Sentry::Internal::Base 'My::Client';
  sub serve($self) {
    return $self->dispatch;
  }

  # Calls back, like DBI's HandleError
  package My::Caller;
  use Sentry::Internal::Base -base;
  sub call($self, $cb) {
    return $cb->();
  }

  # Wrappers of the SDK live in packages hidden from Carp
  package My::Integration;
  use Sentry::Internal::Base;
  Sentry::Internal::Base::hide_from_carp(__PACKAGE__);
  sub wrapper($orig, @args) {
    return $orig->(@args);
  }
}

# Where Fixture::InstrumentationPatcher calls the clients
my $FIXTURE = $INC{'Fixture/InstrumentationPatcher.pm'};

describe 'Sentry::Instrumentation::Patcher' => sub {
  after each => sub { Sentry::Internal::Process->reset_for_tests };

  describe 'around()' => sub {
    it 'wraps a method once and passes the original' => sub {
      my @calls;
      for (1 .. 2) {
        patch_around('My::Counter', increment => sub ($orig, @args) {
          push @calls, 'wrapper';
          return $orig->(@args);
        });
      }

      my $counter = My::Counter->new;
      $counter->increment(2);

      is_deeply [\@calls, $counter->count], [['wrapper'], 2];
    };

    it 'stacks the wrappers of different owners, once per owner' => sub {
      my @calls;
      for my $owner (qw(inner inner outer)) {
        patch_around(
          'My::Counter',
          increment => sub ($orig, @args) {
            push @calls, $owner;
            return $orig->(@args);
          },
          $owner,
        );
      }

      my $counter = My::Counter->new;
      $counter->increment(2);

      is_deeply [\@calls, $counter->count], [[qw(outer inner)], 2];
    };

    it 'is undone by Sentry::Internal::Process->reset_for_tests' => sub {
      my $original = My::Counter->can('increment');
      patch_around(
        'My::Counter',
        increment => sub ($orig, @args) { $orig->(@args) },
        $_,
      ) for qw(first second);
      Sentry::Internal::Process->reset_for_tests;

      is(My::Counter->can('increment'), $original);
    };

    it 'keeps the prototype of the wrapped sub' => sub {
      no strict 'refs';
      *{'My::Counter::with_prototype'} = sub :prototype($) { 1 };
      my $stderr = stderr_of {
        patch_around('My::Counter', 'with_prototype', sub ($orig, @args) {
          $orig->(@args);
        });
      };

      is_deeply [$stderr, prototype \&My::Counter::with_prototype], ['', '$'];
    };

    it 'wraps the copies imported before, if asked to' => sub {
      no strict 'refs';
      *{'My::Exporter::greet'} = sub { 'hello' };
      *{'My::Importer::greet'} = \&My::Exporter::greet;
      *{'My::Importer::Nested::greet'} = \&My::Exporter::greet;
      *{'My::Other::greet'} = sub { 'other' };
      patch_around(
        'My::Exporter',
        greet => sub ($orig, @args) { 'wrapped ' . $orig->(@args) },
        '',
        imported => 1,
      );

      is_deeply
        [
          map { "${_}::greet"->() } qw(
            My::Exporter My::Importer My::Importer::Nested My::Other
          ),
        ],
        ['wrapped hello', 'wrapped hello', 'wrapped hello', 'other'];
    };

    it 'restores the copies it wrapped' => sub {
      no strict 'refs';
      *{'My::Exporter::part'} = sub { 'part' };
      *{'My::Importer::part'} = \&My::Exporter::part;
      patch_around(
        'My::Exporter',
        part => sub ($orig, @) { 'wrapped' },
        '',
        imported => 1,
      );
      Sentry::Internal::Process->reset_for_tests;

      is_deeply [map { "${_}::part"->() } qw(My::Exporter My::Importer)],
        [qw(part part)];
    };

    it 'keeps croak of modules calling their own wrapped methods' => sub {
      patch_around('My::Client', 'dispatch', \&My::Integration::wrapper);

      my $error =
        eval { Fixture::InstrumentationPatcher::command(My::Client->new) } //
        $@;

      is $error, "failed at $FIXTURE line 8.\n";
    };

    it 'keeps croak of methods subclasses call' => sub {
      patch_around('My::Client', 'dispatch', \&My::Integration::wrapper);

      my $error =
        eval { Fixture::InstrumentationPatcher::serve(My::SubClient->new) } //
        $@;

      is $error, "failed at $FIXTURE line 12.\n";
    };

    # The subroutines on the stack name the place of an error, as
    # DBIx::Class and Carp::Clan prefix their messages with: they skip
    # anonymous ones and those of packages hidden from Carp
    it 'adds no named frame to the stack' => sub {
      my $named_callers = sub {
        my @names;
        for (my $level = 1; my @caller = caller $level; $level++) { ## no critic (ControlStructures::ProhibitCStyleForLoops)
          my $name = $caller[3];
          my ($package) = $name =~ /\A(.*)::/;
          push @names, $name
            if $name !~ /::__ANON__\z|\A\(eval\)\z/ &&
              !$Carp::Internal{$package // ''};
        }
        return \@names;
      };
      my $unwrapped = My::Caller->new->call($named_callers);
      patch_around('My::Caller', 'call', \&My::Integration::wrapper);

      is_deeply(My::Caller->new->call($named_callers), $unwrapped);
    };

    # E.g. a route the application points to a wrapped method: renaming
    # the wrapper would rename it for every caller
    it 'keeps wrappers from being named as callbacks' => sub {
      patch_around('My::Caller', 'call', \&My::Integration::wrapper);
      my $wrapper = My::Caller->can('call');
      Sentry::Internal::Stacktrace->name_anonymous_sub($wrapper, 'route');

      is_deeply
        [
          Sub::Util::subname($wrapper),
          Sentry::Instrumentation::Patcher::wrapped_method($wrapper),
          Sentry::Instrumentation::Patcher::wrapped_method(sub {}),
        ],
        ['My::Caller::__ANON__', 'My::Caller::call', undef];
    };

    # The original is called from a relay at the caller's statement
    it 'calls XS methods from the statement unless told not to' => sub {
      no strict 'refs';
      *{"My::Counter::$_"} = \&Scalar::Util::reftype for qw(moved kept);
      my %relayed;
      for my $method (qw(moved kept)) {
        patch_around(
          'My::Counter',
          $method,
          sub ($orig, @args) {
            $relayed{$method} = Sentry::Instrumentation::Patcher::is_relay(
              Sub::Util::subname($orig),
            );
            return $orig->(@args);
          },
          '',
          relocate_messages => $method eq 'moved',
        );
        My::Counter::->can($method)->([]);
      }

      is_deeply \%relayed, { moved => !!1, kept => !!0 };
    };

    it 'names the caller in messages of wrapped calls inside wrapped calls' => sub {
      no strict 'refs';
      *{"My::Counter::$_"} = \&List::Util::first for qw(outer inner);
      patch_around('My::Counter', $_, sub ($orig, @args) { $orig->(@args) })
        for qw(outer inner);
      my (@handled, @warned);
      local $SIG{__DIE__} = sub ($message) { push @handled, $message };
      local $SIG{__WARN__} = sub ($message) { push @warned, $message };
      my $error = eval {
        My::Counter::outer(
          sub {
            My::Counter::inner(
              sub {
                warn "careful\n";
                die "inner\n";
              },
              1,
            );
          },
          1,
        );
        1;
      }
        ? undef
        : $@;

      is_deeply [$error, \@handled, \@warned],
        ["inner\n", ["inner\n"], ["careful\n"]];
    };

    # As perl calls them without the SDK: caller() names the place the
    # message does, e.g. for Plack::Middleware::StackTrace
    describe 'calls the application\'s handlers' => sub {
      # Hints, warnings and hint hash of the fixture's statements
      my @pragmas = Fixture::InstrumentationPatcher::pragmas()->@*;
      my $caller_seen = sub ($seen) {
        return sub ($message) {
          push @$seen, [(caller 0)[0 .. 2, 8 .. 10], $message];
        };
      };

      before each => sub {
        no strict 'refs';
        no warnings 'redefine';
        *{'My::Counter::floor'} = \&POSIX::floor;
        *{'My::Counter::sum'} = \&List::Util::sum;
        *{'My::Counter::first'} = \&List::Util::first;
        patch_around('My::Counter', $_, sub ($orig, @args) { $orig->(@args) })
          for qw(floor sum first);
      };

      it 'with their own handlers in %SIG during the call' => sub {
        my ($die, $warn) = (sub {}, sub {});
        local ($SIG{__DIE__}, $SIG{__WARN__}) = ($die, $warn);
        my @seen;
        My::Counter::first(
          sub {
            push @seen, $SIG{__DIE__}, $SIG{__WARN__};
            0;
          },
          1,
        );

        is_deeply \@seen, [$die, $warn];
      };

      it 'with the warnings the statement that called has on' => sub {
        my @warned;
        local $SIG{__WARN__} = sub ($message) { push @warned, $message };
        {
          no warnings;
          My::Counter::sum('quiet');
        }
        My::Counter::sum('loud');

        is_deeply [map { /"(\w+)"/ } @warned], ['loud'];
      };

      # Per statement and its pragmas, e.g. calls per row
      it 'from one relay per statement' => sub {
        my @relays;
        {
          no strict 'refs';
          *{'My::Counter::reftype'} = \&Scalar::Util::reftype;
        }
        patch_around('My::Counter', 'reftype', sub ($orig, @args) {
          push @relays, $orig;
          $orig->(@args);
        });
        My::Counter::reftype([]) for 1 .. 2;
        My::Counter::reftype([]);

        is_deeply [map { $_ == $relays[0] } @relays], [!!1, !!1, !!0];
      };

      it 'with relocated errors from the statement that called' => sub {
        local $SIG{__DIE__} = $caller_seen->(my $seen = []);
        eval { Fixture::InstrumentationPatcher::floors() };

        my $message = "Usage: POSIX::floor(x) at $FIXTURE line 17.\n";
        is_deeply [$@, $seen],
          [
            $message,
            [
              [
                'Fixture::InstrumentationPatcher',
                $FIXTURE,
                17,
                @pragmas,
                $message,
              ],
            ],
          ];
      };

      it 'with relocated warnings from the statement that called' => sub {
        local $SIG{__WARN__} = $caller_seen->(my $seen = []);
        Fixture::InstrumentationPatcher::sums('many');

        my $message =
          qq{Argument "many" isn't numeric in subroutine entry} .
          " at $FIXTURE line 21.\n";
        is_deeply $seen, [
          ['Fixture::InstrumentationPatcher', $FIXTURE, 21, @pragmas, $message],
        ];
      };

      it 'with errors of the application\'s code where perl calls them' => sub {
        local $SIG{__DIE__} = $caller_seen->(my $seen = []);
        eval { Fixture::InstrumentationPatcher::calls_back_failing() };

        # The callback's pragmas differ from those of the file's subs
        is_deeply [map { [$_->@[0 .. 2, -1]] } @$seen],
          [['Fixture::InstrumentationPatcher', $FIXTURE, 26, "failed\n"]];
      };
      it 'with relocated errors from a file with a quote in its name' => sub {
        local $SIG{__DIE__} = $caller_seen->(my $seen = []);
        eval qq{\n#line 7 odd"name.pl\nMy::Counter::floor(); 1} and ## no critic (BuiltinFunctions::ProhibitStringyEval)
          die 'no error';

        my $message = qq{Usage: POSIX::floor(x) at odd"name.pl line 7.\n};
        is_deeply [map { [$_->@[1, 2, -1]] } @$seen],
          [['odd"name.pl', 7, $message]];
      };
    };

    it 'runs the original alone for calls it does not record' => sub {
      no strict 'refs';
      *{'My::Counter::kind'} = \&Scalar::Util::reftype;
      my @wrapped;
      patch_around(
        'My::Counter',
        'kind',
        sub ($orig, $value) {
          push @wrapped, $value;
          $orig->($value);
        },
        '',
        records => sub ($value) { ref $value eq 'HASH' },
      );
      my @values = ([], {});
      my @kinds = map { My::Counter::kind($_) } @values;

      is_deeply [\@kinds, \@wrapped], [['ARRAY', 'HASH'], [$values[1]]];
    };

    # A predicate is the SDK's code: its error must not reach the
    # application, which then gets the call as the wrapper makes it
    it 'takes a call as recorded if its predicate dies, logging that once' => sub {
      no strict 'refs';
      *{'My::Counter::doubled'} = sub ($value) { 2 * $value };
      patch_around(
        'My::Counter',
        'doubled',
        sub ($orig, $value) { 'wrapped ' . $orig->($value) },
        '',
        records => sub (@) { die "predicate failed\n" },
      );
      my @handled;
      local $SIG{__DIE__} = sub { push @handled, @_ };
      my (@results, $errsv);
      my $stderr = stderr_of {
        local $@ = 'before';
        @results = map { My::Counter::doubled($_) } 1, 2;
        $errsv = $@;
      };

      is_deeply
        [\@results, $errsv, \@handled, [$stderr =~ /: (predicate failed)$/mg]],
        [['wrapped 2', 'wrapped 4'], 'before', [], ['predicate failed']];
    };

    context 'of an inherited method' => sub {
      my $define = sub ($package, $method, $code) {
        no strict 'refs';
        no warnings 'redefine';
        *{"${package}::$method"} = $code;
      };
      my $wrap = sub ($package, $method, %options) {
        patch_around(
          $package,
          $method,
          sub ($orig, @args) { 'wrapped ' . $orig->(@args) },
          '',
          %options,
        );
      };

      it 'calls what the parent defines at the time of the call' => sub {
        @My::Late::Child::ISA = ('My::Late::Parent');
        $define->('My::Late::Parent', greet => sub ($class) { 'early' });
        $wrap->('My::Late::Child', 'greet');
        $define->('My::Late::Parent', greet => sub ($class) { 'late' });

        is_deeply [My::Late::Child->greet, My::Late::Parent->greet],
          ['wrapped late', 'late'];
      };

      it 'does so for calls it does not record, too' => sub {
        @My::Skipped::Child::ISA = ('My::Skipped::Parent');
        $define->('My::Skipped::Parent', greet => sub ($class, $who) { $who });
        $wrap->('My::Skipped::Child', 'greet', records => sub (@) { 0 });
        $define->('My::Skipped::Parent', greet => sub ($class, $who) {
          "late $who";
        });

        is(My::Skipped::Child->greet('you'), 'late you');
      };

      it 'leaves the method to the parent after Sentry::Internal::Process->reset_for_tests' => sub {
        @My::Restored::Child::ISA = ('My::Restored::Parent');
        $define->('My::Restored::Parent', greet => sub ($class) { 'early' });
        $wrap->('My::Restored::Child', 'greet');
        Sentry::Internal::Process->reset_for_tests;
        $define->('My::Restored::Parent', greet => sub ($class) { 'late' });

        is(My::Restored::Child->greet, 'late');
      };
    };

    it 'dies for unknown methods' => sub {
      eval { patch_around('My::Counter', nope => sub {}) };
      like $@, qr/no such method/;
    };
  };

  describe 'when_loaded()' => sub {
    it 'runs right away for loaded modules' => sub {
      my $ran = 0;
      local $INC{'My/Counter.pm'} = __FILE__;
      when_loaded('My::Counter' => sub { $ran++ });

      is $ran, 1;
    };

    it 'runs after the application loads the module' => sub {
      my @events;
      when_loaded('Lazy::Module' => sub {
        push @events, 'patched ' . Lazy::Module->hello;
      });
      push @events, 'before require';

      require Lazy::Module;
      push @events, 'after require';

      is_deeply [\@events, $INC{'Lazy/Module.pm'} =~ m{t/lib/Lazy/Module.pm$}],
        [['before require', 'patched hello', 'after require'], 1];
    };

    # A module loaded while another one compiles: callbacks it runs may
    # wait for the other one, which is in %INC already
    it 'waits for a module still compiling' => sub {
      my @events;
      when_loaded('Lazy::Derived' => sub { push @events, 'derived loaded' });
      when_loaded('Lazy::Base' => sub {
        when_loaded('Lazy::Derived' => sub {
          push @events, 'patched ' . Lazy::Derived->derived_method;
        });
        when_loaded('Lazy::Base' => sub {
          push @events, 'patched ' . Lazy::Base->base_method;
        });
      });
      require Lazy::Derived;

      is_deeply \@events, ['patched base', 'derived loaded', 'patched derived'];
    };

    it 'catches up with modules loaded past the hook' => sub {
      my $ran = 0;
      when_loaded('Lazy::Elsewhere' => sub { $ran++ });
      $INC{'Lazy/Elsewhere.pm'} = __FILE__;
      Sentry::Instrumentation::Patcher::run_pending();
      Sentry::Instrumentation::Patcher::run_pending();

      is $ran, 1;
    };

    it 'catches up with them when a root span starts' => sub {
      my $ran = 0;
      Sentry::SDK->init({
        transport => Sentry::Transport::Memory->new,
        default_integrations => 0,
      });
      when_loaded('Lazy::BeforeRootSpan' => sub { $ran++ });
      $INC{'Lazy/BeforeRootSpan.pm'} = __FILE__;
      Sentry::Scope->get_current_scope->start_span({ name => 'job' });
      Sentry::SDK->close;
      fresh_scopes();

      is $ran, 1;
    };

    # The client sets up the integrations, whose patches these are
    it 'leaves them be at a root span without client' => sub {
      my $ran = 0;
      when_loaded('Lazy::WithoutClient' => sub { $ran++ });
      local $INC{'Lazy/WithoutClient.pm'} = __FILE__;
      Sentry::Scope->get_current_scope->start_span({ name => 'job' })->end;

      is $ran, 0;
    };

    it 'leaves errors of the module to the application' => sub {
      my $ran = 0;
      when_loaded('Lazy::Broken' => sub { $ran++ });

      eval { require Lazy::Broken };
      like $@, qr/Lazy::Broken is broken/;
      is $ran, 0;
    };

    it 'never lets a failing callback break the require' => sub {
      when_loaded('Lazy::Failing' => sub { die 'callback failed' });
      $INC{'Lazy/Failing.pm'} = __FILE__;

      my $lived;
      my $stderr = stderr_of {
        $lived = eval {
          Sentry::Instrumentation::Patcher::run_pending();
          1;
        };
      };
      ok $lived;
      like $stderr, qr/Instrumenting Lazy\/Failing\.pm failed/;
    };
  };
};

runtests;
