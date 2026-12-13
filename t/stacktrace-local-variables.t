use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception throw_frames);
use Local::Spec;

use Carp ();
use Exception::Class ('My::TracedError');
use File::Basename qw(dirname);
use File::Spec ();
use Local::Mock qw(stub);
use Sentry::Internal::JSON qw(decode_json encode_json);
use Sentry::SDK;
use Sentry::Internal::Stacktrace::LocalVariables;
use Sentry::Internal::Stacktrace::Origin;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Internal::Clock;
use Sentry::Transport::Memory;
use Tie::Hash ();
use Try::Tiny;
use Sentry::Internal::Process ();

# Not a lexical, which would be in scope in the frames of this file
our $Transport;

# Where Sentry::Fake (defined by the tests) is loaded from to pass for a
# module of the SDK: only those of the SDK's directory are. Not a lexical,
# see $Transport.
our $SDK_FAKE = dirname($INC{'Sentry/SDK.pm'}) . '/Fake.pm';

sub init(%options) {
  $Transport = Sentry::Transport::Memory->new;
  Sentry::Internal::Process->reset_for_tests;
  # The spec runner lives below the project root, but is no application
  # code: its frames would take the place of those of this file
  Sentry::SDK->init({
    transport => $Transport,
    project_root => $FindBin::RealBin,
    in_app_exclude => ['Local::Spec'],
    %options,
  });
  return;
}

# The frames of the captured exception, outermost first, as sent
sub frames_of($exception) {
  $Transport->clear;
  Sentry::SDK->capture_exception($exception);
  my $event = decode_json(encode_json($Transport->events->[0]));
  return throw_frames($event);
}

# Like URI, an object whose string is a URL
package My::Uri {
  use overload '""' => sub { $_[0]{url} }, fallback => 1;
}

# The variables of the frames of this file, innermost first
sub variables_of($exception) {
  my $file = File::Spec->rel2abs(__FILE__);
  return [
    map { $_->{vars} } reverse grep { $_->{abs_path} eq $file } frames_of(
      $exception,
    )->@*,
  ];
}

sub fails($argument) {
  my $local = 'inner';
  die "failed\n";
}

sub calls_fails {
  my $count = 2;
  fails('given');
}

sub croaks {
  my $croaking = 1;
  Carp::croak('croaked');
}
sub confesses {
  my $confessing = 1;
  Carp::confess('confessed');
}

# Subroutines of a file with a lexical of its own, like a cache
{
  my $File_cache = 'cached';
  sub uses_cache {
    my $value = $File_cache;
    die "failed\n";
  }
  sub ignores_cache {
    my $value = 1;
    die "failed\n";
  }
}

our $Report;

sub reports($argument) {
  my ($local, $password) = ('inner', 'secret');
  $Report->();
  return;
}

sub calls_reports {
  my $count = 2;
  reports('given');
}

# The variables of the innermost frames of the event's stack trace: of
# $report, reports and calls_reports
sub captured_variables($event_stacktrace, $report) {
  $Transport->clear;
  local $Report = $report;
  calls_reports();
  my $event = decode_json(encode_json($Transport->events->[0]));
  return [
    map { $_->{vars} } (reverse $event_stacktrace->($event)->{frames}->@*)[0 ..
      2],
  ];
}

describe 'Local variables of the place an event is captured at' => sub {
  # Not a lexical, which would be in scope in the frames of the tests
  our @At_capture = (
    {}, # the code capturing
    {
      '$argument' => 'given',
      '$local' => 'inner',
      '$password' => '[Filtered]',
    },
    { '$count' => 2 },
  );

  it 'are those of a message with attach_stacktrace' => sub {
    init(attach_stacktrace => 1);

    is_deeply
      captured_variables(
        sub ($event) { $event->{exception}{values}[0]{stacktrace} },
        sub { Sentry::SDK->capture_message('hello') },
      ),
      \@At_capture;
  };

  it 'are those of an exception without a known throw' => sub {
    init();

    is_deeply
      captured_variables(
        sub ($event) { thrown_exception($event)->{stacktrace} },
        sub { Sentry::SDK->capture_exception(bless {}, 'My::NeverThrown') },
      ),
      \@At_capture;
  };

  it 'are not taken without include_local_variables' => sub {
    init(attach_stacktrace => 1, include_local_variables => 0);

    is_deeply
      captured_variables(
        sub ($event) { $event->{exception}{values}[0]{stacktrace} },
        sub { Sentry::SDK->capture_message('hello') },
      ),
      [(undef) x 3];
  };
};

describe 'Local variables of stack frames' => sub {
  before each => sub { init() };

  it 'are those in scope at each frame where the exception was thrown' => sub {
    eval { calls_fails() };

    is_deeply variables_of($@), [
      { '$argument' => 'given', '$local' => 'inner' },
      { '$count' => 2 },
      {}, # the test
      {}, # runtests at the top of the file
    ];
  };

  it 'are those of the code of a string eval, not of its frame' => sub {
    my $outer = 'outer';
    eval {
      my $in_eval = 1;
      eval q{ my $in_string_eval = 2; calls_fails() }; ## no critic (BuiltinFunctions::ProhibitStringyEval)
      die $@;
    };

    # Innermost first: fails, calls_fails, the call in the string eval
    # and the place of the eval in this file
    my @frames = reverse frames_of($@)->@*;
    is_deeply
      [
        map {
          [$_->{filename} =~ /\A\(eval/ ? 'string eval' : 'file', $_->{vars}]
        } @frames[2, 3],
      ],
      [
        [
          'string eval',
          { '$in_string_eval' => 2, '$in_eval' => 1, '$outer' => 'outer' },
        ],
        ['file', undef],
      ];
  };

  it 'are matched to the frames of an exception object with a trace' => sub {
    my $object = sub {
      my $id = 7;
      My::TracedError->throw('traced');
    };
    eval { $object->() };

    is_deeply variables_of($@)->[0], { '$id' => 7 };
  };

  it 'of a named subroutine leave out lexicals of the file it does not use' => sub {
    my @variables = map {
      eval { $_->() };
      variables_of($@)->[0];
    } \&uses_cache, \&ignores_cache;

    is_deeply \@variables, [
      { '$value' => 'cached', '$File_cache' => 'cached' },
      { '$value' => 1 },
    ];
  };

  it 'are those of the original throw after a rethrow' => sub {
    eval {
      eval { calls_fails() };
      my $rethrown_at = 'outer';
      die $@;
    };

    is_deeply variables_of($@)->[0], {
      '$argument' => 'given',
      '$local' => 'inner',
    };
  };

  it 'are values of the moment of the throw, not keeping objects alive' => sub {
    my $destroyed = 0;

    package My::Guard {
      sub DESTROY {
        ${$_[0]{destroyed}}++;
      }
    }
    eval {
      my $guard = bless { destroyed => \$destroyed }, 'My::Guard';
      my @list = (1, 2);
      die "failed\n";
    };
    my $destroyed_before_capture = $destroyed;

    is_deeply [$destroyed_before_capture, variables_of($@)->[0]{'@list'}],
      [1, [1, 2]];
  };

  it 'are scrubbed like the other data of events' => sub {
    init(denylist => ['customer']);
    eval {
      my $password = 'secret';
      my %headers = (Authorization => 'Bearer x', Accept => 'text/html');
      my $customer = 'Jane';
      die "failed\n";
    };

    is_deeply variables_of($@)->[0], {
      '$password' => '[Filtered]',
      '%headers' => { Authorization => '[Filtered]', Accept => 'text/html' },
      '$customer' => '[Filtered]',
    };
  };

  # By their form, whatever the names: URLs, argument lists, headers
  it 'have credentials in their values filtered' => sub {
    eval {
      my $endpoint = bless {
        url => 'https://admin:hunter2@api.example.com/v1?token=abc&x=1',
      }, 'My::Uri';
      my @login = (user => 'jane', password => 'S3cret!');
      my %cfg = (
        db => { conn => 'postgres://u:pw@db/x' },
        ldap_bindpw => 'ldappw',
        hmac => 'deadbeef',
      );
      my $header = 'Bearer eyJhbGciOi';
      die "failed\n";
    };

    is_deeply variables_of($@)->[0], {
      '$endpoint' => 'https://api.example.com/v1?token=[Filtered]&x=1',
      '@login' => [user => 'jane', password => '[Filtered]'],
      '%cfg' => {
        db => { conn => 'postgres://db/x' },
        ldap_bindpw => '[Filtered]',
        hmac => '[Filtered]',
      },
      '$header' => 'Bearer [Filtered]',
    };
  };

  it 'are three levels deep, limited in breadth and length, objects as strings' => sub {
    my $object = bless {}, 'My::Object';
    eval {
      my $deep = { a => { b => { c => { d => 1 } } }, list => [[[[1]]]] };
      my @list = ([[1, [2]]]);
      my @wide = (1 .. 12);
      my $long = 'x' x 2000;
      my $thing = $object;
      die "failed\n";
    };

    is_deeply variables_of($@)->[0], {
      '$deep' => { a => { b => { c => '[Object]' } }, list => [['[Array]']] },
      '$long' => ('x' x 1021) . '...',
      '$object' => "$object",
      '$thing' => "$object",
      '@list' => [[[1, '[Array]']]],
      '@wide' => [1 .. 10, '[MaxProperties ~]'],
    };
  };

  # The same hash shows the same keys; of a huge one, any (sorting all of
  # them at every die would take too long)
  it 'take the first 10 keys of wide hashes, any 10 of huge ones' => sub {
    eval {
      my %wide = map { (sprintf('k%02d', $_) => $_) } 1 .. 12;
      my %huge = map { (sprintf('k%04d', $_) => $_) } 1 .. 1000;
      die "failed\n";
    };
    my $variables = variables_of($@)->[0];
    my %huge = $variables->{'%huge'}->%*;
    my $more = delete $huge{'...'};

    is_deeply
      [
        $variables->{'%wide'},
        [$more, scalar keys %huge],
        [grep { $huge{$_} != substr $_, 1 } keys %huge],
      ],
      [
        {
          (map { (sprintf('k%02d', $_) => $_) } 1 .. 10),
          '...' => '[MaxProperties ~]',
        },
        ['[MaxProperties ~]', 10],
        [],
      ];
  };

  # 10 arrays of 10 strings cut to 1024 characters: the budget runs out in
  # the 8th string of the last one
  it 'stop at the budget of text within a frame, too' => sub {
    eval {
      my ($a0, $a1, $a2, $a3, $a4, $a5, $a6, $a7, $a8, $a9) =
        map { [('x' x 2000) x 10] } 0 .. 9;
      die "failed\n";
    };
    my $cut = ('x' x 1021) . '...';

    is_deeply variables_of($@)->[0], {
      (map { ("\$a$_" => [($cut) x 10]) } 0 .. 8),
      '$a9' => [($cut) x 8, '[MaxProperties ~]'],
    };
  };

  # Text that looks like a number can be as long as any
  it 'cut keys and digits like other text' => sub {
    eval {
      my $digits = '1' x 2000;
      my %long_keys = (('k' x 2000) => '7' x 2000);
      die "failed\n";
    };

    is_deeply variables_of($@)->[0], {
      '$digits' => ('1' x 1021) . '...',
      '%long_keys' => { ('k' x 1021) . '...' => ('7' x 1021) . '...' },
    };
  };

  # 50 values below the first level, shared: $lines may take 25 (the third
  # array it looks into takes it past that), $order gets the rest
  it 'are copied up to a budget of nested values per frame' => sub {
    eval {
      my $lines = [map { [1 .. 10] } 1 .. 10];
      my $order = { id => 2, items => [{ sku => 2 }] };
      die "failed\n";
    };

    is_deeply variables_of($@)->[0], {
      '$lines' => [([1 .. 10]) x 3, ('[Array]') x 7],
      '$order' => { id => 2, items => [{ sku => 2 }] },
    };
  };

  it 'leave a hash being iterated and tied ones alone' => sub {
    tie my %tied, 'Tie::StdHash';
    %tied = (key => 'value');
    my %iterated = map { ($_ => 1) } 1 .. 3;
    my $nested = { iterated => \%iterated, tied => \%tied };
    my $iterations = 0;
    while (my ($key) = each %iterated) {
      eval { die "failed\n" };
      last if ++$iterations > 3;
    }
    my $variables = variables_of($@)->[0];

    is_deeply [$iterations, @$variables{qw(%iterated %tied $nested)}],
      [
        3,
        '[Object]',
        '[Object]',
        { iterated => '[Object]', tied => '[Object]' },
      ];
  };

  it 'are not taken without include_local_variables' => sub {
    init(include_local_variables => 0);
    eval { calls_fails() };

    is_deeply [grep { defined } variables_of($@)->@*], [];
  };

  it 'are not taken for exceptions the SDK throws' => sub {
    package Sentry::Fake {
      sub throws {
        my $internal = 1;
        die "internal\n";
      }
    }
    local $INC{'Sentry/Fake.pm'} = $SDK_FAKE;
    eval { Sentry::Fake::throws() };

    is(
      Sentry::Internal::Stacktrace::Registry->variables_for("internal\n"),
      undef,
    );
  };

  it 'go to the innermost 50 frames of a recursion' => sub {
    my $recurses;
    $recurses = sub ($depth) {
      return $recurses->($depth - 1) if $depth;
      die "deep\n";
    };
    eval { $recurses->(59) };

    is_deeply [map { $_ && $_->{'$depth'} } variables_of($@)->@*],
      [0 .. 49, (undef) x 12];
  };

  # Their levels are counted frame by frame: the frames of the application
  # beyond those left out of a deep stack (see Sentry::Internal::Stacktrace)
  # get none rather than another frame's
  it 'are not taken beyond frames left out of a deep stack' => sub {
    init(in_app_exclude => ['Local::Spec', 'My::DeepLibrary']);

    package My::DeepLibrary {
      no warnings 'recursion'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)

      sub recurses($depth) {
        my $library = $depth;
        return $depth ? recurses($depth - 1) : die "deep library\n";
      }
    }
    my $calls_library = sub {
      my $application = 1;
      My::DeepLibrary::recurses(2500);
    };
    eval { $calls_library->() };

    is_deeply [grep { defined } variables_of($@)->@*], [];
  };

  # About 100,000 characters for a stack: a frame is taken whole while some
  # are left. Each frame here has 10 strings cut to 1024 characters, and
  # the name of its hash's key.
  it 'go to the innermost frames up to a budget of text per stack' => sub {
    my $recurses;
    $recurses = sub ($depth) {
      my %texts = (key => [('x' x 2000) x 10]);
      return $recurses->($depth - 1) if $depth;
      die "deep\n";
    };
    eval { $recurses->(19) };

    is_deeply [map { $_ && $_->{'$depth'} } variables_of($@)->@*],
      [0 .. 9, (undef) x 12];
  };

  it 'are not taken for exceptions the SDK croaks with' => sub {
    package Sentry::Fake {
      sub croaks {
        my $internal = 1;
        Carp::croak('internal');
      }
    }
    local $INC{'Sentry/Fake.pm'} = $SDK_FAKE;
    eval { Sentry::Fake::croaks() };

    is(Sentry::Internal::Stacktrace::Registry->variables_for($@), undef);
  };

  it 'are those of the caller of croak and confess' => sub {
    is_deeply
      [
        map {
          eval { $_->() };
          variables_of($@)->[0];
        } \&croaks, \&confesses,
      ],
      [{ '$croaking' => 1 }, { '$confessing' => 1 }];
  };

  # CGI::Carp makes every die compiled after it a call of its own die
  # (CORE::GLOBAL::die), which throws, and replaces the warn handler: in a
  # process of its own
  for my $import ('', 'qw(fatalsToBrowser)') {
    it "are those of the thrower under CGI::Carp $import" => sub {
      my $code = <<~"PERL";
        use CGI::Carp $import;
        use Sentry::Internal::JSON qw(encode_json);
        use Sentry::SDK;
        use Sentry::Transport::Memory;
        my \$transport = Sentry::Transport::Memory->new;
        Sentry::SDK->init({ transport => \$transport });
        sub fails { my (\$argument) = \@_; my \$local = 'inner'; die "failed\\n" }
        sub calls_fails { my \$count = 2; fails('given') }
        eval { calls_fails() };
        Sentry::SDK->capture_exception(\$@);
        my \$frames = \$transport->events->[0]{exception}{values}[-1]{stacktrace}{frames};
        print encode_json([map { \$_->{vars} } grep { (\$_->{function} // '') =~ /fails/ } reverse \@\$frames]);
        PERL
      open my $child,
        '-|',
        $^X,
        (map { "-I$_" } grep { !ref } @INC),
        '-e',
        $code or die "Cannot run perl: $!";
      my $output = do {
        local $/ = undef;
        readline $child;
      };
      close $child;

      is_deeply [decode_json($output || '[]'), $?],
        [
          [{ '$argument' => 'given', '$local' => 'inner' }, { '$count' => 2 }],
          0,
        ];
    };
  }

  it 'are taken for exceptions caught by Try::Tiny' => sub {
    my $error;
    try {
      my $in_try = 1;
      die "failed\n";
    } catch {
      $error = $_;
    };

    is_deeply variables_of($error)->[0], { '$in_try' => 1, '$error' => undef };
  };
};

describe 'Sentry::Internal::Stacktrace::LocalVariables' => sub {
  my $local_variables = Sentry::Internal::Stacktrace::LocalVariables->new;
  my $frames = sub { Sentry::Internal::Stacktrace->from_caller->caller_frames };

  it 'takes the frames of the application only' => sub {
    my $variables = Sentry::Internal::Stacktrace::LocalVariables->new(
      origin => Sentry::Internal::Stacktrace::Origin->new(in_app_exclude => [
        'My::Lib',
        'Local::Spec',
      ]),
    );

    package My::Lib {
      sub nested($lib_depth, $code) {
        return $lib_depth ? nested($lib_depth - 1, $code) : $code->();
      }
    }
    my $app;
    $app = sub ($app_depth) {
      return $app_depth
        ? $app->($app_depth - 1)
        : My::Lib::nested(3, sub {
          my $closed_over = $app_depth;
          $variables->capture($frames->());
        });
    };
    my @captured = map { $app->($_) } 6, 0;

    # The callback (closing over $app_depth), $app 7 times and this test,
    # none of the library's frames in between
    is_deeply
      [
        map {
          my ($captured, $frames) = @$_;
          [
            map { [grep { /_depth\z/ } keys $_->[2]->%*] } @$captured[0 ..
              $frames],
          ];
        } [$captured[0], 8], [$captured[1], 2],
      ],
      [[(['$app_depth']) x 8, []], [(['$app_depth']) x 2, []]];
  };

  it 'takes those of the application calling the SDK' => sub {
    package Sentry::Fake {
      sub captures($frames, $code) {
        my $internal = 1;
        $code->($frames->());
      }
    }
    local $INC{'Sentry/Fake.pm'} = $SDK_FAKE;
    my $application = 'app';
    my @captured = map {
      my $method = $_;
      my $takes = sub ($stack) { $local_variables->$method($stack) };
      Sentry::Fake::captures($frames, $takes);
    } qw(capture capture_from_caller);

    is_deeply [map { $_ && [sort keys $_->[0][2]->%*] } @captured],
      [undef, [qw($application $frames $local_variables $method $takes)]];
  };

  # Counted at every throw, also of exceptions caught right away
  it 'takes the stacks of up to 200 throws per second' => sub {
    my $variables = Sentry::Internal::Stacktrace::LocalVariables->new;
    my $now = 1000;
    stub('Sentry::Internal::Clock', 'system_monotonic', sub () { $now });
    my @taken = map { $variables->capture($frames->()) } 1 .. 250;
    $now++;
    push @taken, $variables->capture($frames->());

    is_deeply [map { defined $_ } @taken], [(!!1) x 200, (!!0) x 50, !!1];
  };
};

describe 'Events' => sub {
  before each => sub { init() };

  # Within one second
  my $events_with_variables = sub ($throws, $reported) {
    stub('Sentry::Internal::Clock', 'system_monotonic', sub () { 1000 });
    eval { calls_fails() } for 1 .. $throws;
    my @variables = map {
      eval { calls_fails() };
      variables_of($@)->[0];
    } 1 .. $reported;
    return scalar grep { defined } @variables;
  };

  it 'send the variables of up to 50 stacks per second' => sub {
    is $events_with_variables->(0, 60), 50;
  };

  it 'are not denied variables by exceptions caught before' => sub {
    is $events_with_variables->(60, 1), 1;
  };

  it 'are sent without variables after 200 throws in a second' => sub {
    is $events_with_variables->(200, 1), 0;
  };
};

runtests;
