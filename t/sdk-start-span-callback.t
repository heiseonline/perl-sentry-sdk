use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Match  qw(is_matching hex_id number of_type uuid);
use Local::Scopes qw(fresh_scopes);
use Scalar::Util  qw(refaddr);
use Sentry::Internal::SpanStatus;
use Sentry::SDK;
use Sentry::Test;

# https://develop.sentry.dev/sdk/telemetry/spans/#starting-spans: the
# callback form of start_span ends the span itself and sets its status on
# errors

# The whole span as sent, its attributes (of the machine and SDK) by kind.
# A field given as undef must not exist.
sub sent_span ($name, %fields) {
  my %span = (
    attributes      => of_type('HASH'),
    end_timestamp   => number(),
    is_segment      => !!0,
    name            => $name,
    parent_span_id  => hex_id(16),
    span_id         => hex_id(16),
    start_timestamp => number(),
    status          => 'ok',
    trace_id        => uuid(),
    %fields,
  );
  delete @span{ grep { !defined $span{$_} } keys %span };
  return \%span;
}

sub sent_root_span ($name, %fields) {
  return sent_span($name, is_segment => !!1, parent_span_id => undef, %fields);
}

# The context the calling block was called in
sub block_context () {
  my $want = (caller 1)[5];
  return $want ? 'list' : defined $want ? 'scalar' : 'void';
}

describe 'Sentry::SDK->start_span with a block' => sub {
  my $sentry;
  before each => sub {
    fresh_scopes();
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  };
  after each => sub { Sentry::Test->stop };

  it 'returns what the block returns, in the context of the call' => sub {
    my @list
      = Sentry::SDK->start_span({ name => 'a' }, sub { (block_context(), 2) });
    my $scalar
      = Sentry::SDK->start_span({ name => 'b' }, sub { block_context() });
    my $void;
    Sentry::SDK->start_span({ name => 'c' }, sub { $void = block_context() });

    is_deeply [\@list, $scalar, $void], [['list', 2], 'scalar', 'void'];
  };

  it 'runs the block with the new span active, the one before after it' =>
    sub {
      my $outer = Sentry::SDK->start_span({ name => 'request' });
      my ($given, $active) = Sentry::SDK->start_span({ name => 'work' },
        sub ($span) { ($span, Sentry::SDK->get_current_span) });

      is_deeply [
        refaddr $given == refaddr $active,
        $given->has_ended,
        refaddr(Sentry::SDK->get_current_span) == refaddr $outer
      ],
      [!!1, !!1, !!1];
    };

  it 'nests: a block inside a block runs in a child span' => sub {
    Sentry::SDK->start_span(
      { name => 'outer' },
      sub ($outer) {
        Sentry::SDK->start_span({ name => 'inner' }, sub ($inner) { });
      }
    );

    my ($inner, $outer) = $sentry->spans->@*;
    is_matching [$inner, $outer],
      [
        sent_span(
          'inner',
          trace_id       => $outer->{trace_id},
          parent_span_id => $outer->{span_id}
        ),
        sent_root_span('outer'),
      ];
    is +Sentry::SDK->get_current_span, undef, 'no span active afterwards';
  };

  it 'ends the span with status error if the block dies, and rethrows the '
    . 'same exception, without calling the die handler again' => sub {
      my $exception = bless {}, 'My::Exception';
      my $dies      = 0;
      my $caught    = do {
        local $SIG{__DIE__} = sub { $dies++ };
        eval {
          Sentry::SDK->start_span({ name => 'work' }, sub { die $exception });
          1;
        } ? undef : $@;
      };

      is_deeply [refaddr $caught, $dies], [refaddr $exception, 1];
      is_matching $sentry->spans, [sent_root_span('work', status => 'error')];
      is +Sentry::SDK->get_current_span, undef, 'no span active afterwards';
    };

  it 'calls the die handler once, with the SDK\'s in place' => sub {
    my $dies = 0;
    my $sdk  = $SIG{__DIE__};
    local $SIG{__DIE__} = sub { $dies++; $sdk->(@_) };
    my $ok = eval {
      Sentry::SDK->start_span({ name => 'work' }, sub { die "Failed\n" });
      1;
    };

    is_deeply [$ok, $@, $dies], [undef, "Failed\n", 1];
    is_matching $sentry->spans, [sent_root_span('work', status => 'error')];
  };

  it 'rethrows a string exception as it was, with the status set inside' =>
    sub {
      my $ok = eval {
        Sentry::SDK->start_span(
          { name => 'work' },
          sub ($span) {
            $span->set_status(Sentry::Internal::SpanStatus::OK);
            die "Failed\n";
          }
        );
        1;
      };

      is_deeply [$ok, $@], [undef, "Failed\n"];
      is_matching $sentry->spans, [sent_root_span('work', status => 'ok')],
      'a status set in the block stays';
    };

  it 'leaves $@, $! and $? as the block left them' => sub {
    my @left = do {
      local ($@, $!, $?);
      Sentry::SDK->start_span(
        { name => 'work' },
        sub {
          eval { die "Caught\n" };
          ($!, $?) = (2, 256);
        }
      );
      ($@, 0+ $!, $?);
    };

    is_deeply \@left, ["Caught\n", 2, 256];
  };

  it 'ends the span when loop control leaves the block' => sub {
    for my $i (1) {
      no warnings 'exiting';
      Sentry::SDK->start_span({ name => 'work' }, sub {last});
    }

    is_matching $sentry->spans, [sent_root_span('work')];
  };

  it 'continues the trace inside continue_trace' => sub {
    my ($trace_id, $parent) = ('a' x 32, 'b' x 16);
    Sentry::SDK->continue_trace(
      { 'sentry-trace' => "$trace_id-$parent-1" },
      sub ($scope) {
        Sentry::SDK->start_span({ name => 'job' }, sub { });
      }
    );

    is_matching $sentry->spans,
      [sent_root_span('job', trace_id => $trace_id, parent_span_id => $parent)];
  };

  it 'starts a trace of its own inside new_trace' => sub {
    my $outer = Sentry::SDK->start_span({ name => 'daemon' });
    Sentry::SDK->new_trace(sub ($scope) {
      Sentry::SDK->start_span({ name => 'job' }, sub { });
    });
    $outer->end;

    my ($job, $daemon) = $sentry->spans->@*;
    is_matching [$job, $daemon],
      [sent_root_span('job'), sent_root_span('daemon')];
    isnt $job->{trace_id}, $daemon->{trace_id}, 'a trace of its own';
  };

  it 'keeps the span before active with active => 0' => sub {
    my $outer  = Sentry::SDK->start_span({ name => 'request' });
    my $active = Sentry::SDK->start_span(
      { name => 'work', active => 0 },
      sub { Sentry::SDK->get_current_span }
    );

    is refaddr $active, refaddr $outer;
  };

  it 'runs the block with a span not recorded in a trace not sampled' => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 0 });
    my ($outer, $inner) = Sentry::SDK->start_span(
      { name => 'request' },
      sub ($outer) {
        (
          $outer,
          Sentry::SDK->start_span({ name => 'work' }, sub ($span) {$span})
        );
      }
    );

    is_deeply [ref $outer, ref $inner, $inner->has_ended, $sentry->spans],
      ['Sentry::Tracing::NoopSpan', 'Sentry::Tracing::NoopSpan', !!1, []];
  };

  it 'dies at the caller if the block is no code' => sub {
    eval { Sentry::SDK->start_span({ name => 'work' }, {}) };
    like $@,
      qr/\Astart_span takes a code reference as block at \Q${\__FILE__}\E/;
  };

  it 'runs the block with a span not recorded if tracing is off' => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => undef });
    my ($class, $result) = Sentry::SDK->start_span({ name => 'work' },
      sub ($span) { (ref $span, 'result') });

    is_deeply [$class, $result, $sentry->spans],
      ['Sentry::Tracing::NoopSpan', 'result', []];
  };
};

describe 'Sentry::SDK->start_span with a block, not initialized' => sub {
  it 'runs the block with a span not recorded' => sub {
    fresh_scopes();
    my ($class, $result) = Sentry::SDK->start_span({ name => 'work' },
      sub ($span) { (ref $span, 'result') });

    is_deeply [$class, $result], ['Sentry::Tracing::NoopSpan', 'result'];
  };
};

runtests;
