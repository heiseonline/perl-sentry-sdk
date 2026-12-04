use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::FeatureFlags;
use Sentry::JSON qw(false true);
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;
use Sentry::Tracing::Span;
use Sentry::Tracing::Transaction;

sub flags (@pairs) {
  my @entries;
  while (my ($flag, $result) = splice @pairs, 0, 2) {
    push @entries, { flag => $flag, result => $result };
  }
  return \@entries;
}

sub flag_context ($event) {
  return $event->{contexts}{flags};
}

describe 'Sentry::FeatureFlags' => sub {
  my $flags;

  before each => sub {
    $flags = Sentry::FeatureFlags->new;
  };

  it 'keeps the flags in the order they were evaluated' => sub {
    $flags->set(a => 1)->set(b => 0);

    is_deeply $flags->entries, flags(a => !!1, b => !!0);
  };

  it 'makes a flag evaluated again the most recent, with its new result' =>
    sub {
      $flags->set(a => 1)->set(b => 1)->set(a => 0);

      is_deeply $flags->entries, flags(b => !!1, a => !!0);
    };

  it 'drops the flag evaluated longest ago beyond its capacity' => sub {
    $flags->set("flag$_" => 1) for 1 .. Sentry::FeatureFlags::CAPACITY;
    $flags->set(flag1    => 0);    # flag2 is the oldest now
    $flags->set(new      => 1);

    is_deeply $flags->entries,
      flags(
        (map { ("flag$_" => !!1) } 3 .. Sentry::FeatureFlags::CAPACITY),
        flag1 => !!0,
        new   => !!1,
      );
  };

  it 'takes results by Perl\'s truth' => sub {
    $flags->set(zero => 0)
      ->set(empty      => '')
      ->set(undef      => undef)
      ->set(json_false => false)
      ->set(string     => 'off')
      ->set(json_true  => true);

    is_deeply $flags->entries,
      flags(
        zero       => !!0,
        empty      => !!0,
        undef      => !!0,
        json_false => !!0,
        string     => !!1,
        json_true  => !!1,
      );
  };

  it 'clones independently' => sub {
    $flags->set(a => 1);
    my $clone = $flags->clone->set(b => 1);
    $flags->set(c => 1);

    is_deeply [$flags->entries, $clone->entries],
      [flags(a => !!1, c => !!1), flags(a => !!1, b => !!1)];
  };

  it 'merges, later buffers counting as more recent' => sub {
    my $merged = Sentry::FeatureFlags->merged(
      Sentry::FeatureFlags->new->set(a => 1)->set(b => 1),
      Sentry::FeatureFlags->new->set(a => 0)->set(c => 1),
    );

    is_deeply $merged->entries, flags(b => !!1, a => !!0, c => !!1);
  };

  it 'is the flags context with JSON booleans' => sub {
    $flags->set(a => 1)->set(b => 0);

    is_deeply $flags->to_context,
      { values =>
        [{ flag => 'a', result => true }, { flag => 'b', result => false }] };
  };
};

describe 'Sentry::Tracing::Span->set_flag' => sub {
  my $span;

  before each => sub {
    $span = Sentry::Tracing::Span->new;
  };

  it 'sends the flags as data with JSON booleans' => sub {
    $span->set_flag(a => 1)->set_flag(b => 0);
    $span->set_data(other => 'x');

    is_deeply $span->TO_JSON->{data},
      {
        'flag.evaluation.a' => true,
        'flag.evaluation.b' => false,
        other               => 'x',
      };
  };

  it 'records the first MAX_FLAGS flags, and new results of those' => sub {
    $span->set_flag("flag$_" => 1) for 1 .. Sentry::Tracing::Span::MAX_FLAGS;
    $span->set_flag(late     => 1);
    $span->set_flag(flag1    => 0);

    is_deeply $span->TO_JSON->{data},
      {
        (
          map { ("flag.evaluation.flag$_" => true) }
          2 .. Sentry::Tracing::Span::MAX_FLAGS
        ),
        'flag.evaluation.flag1' => false,
      };
  };

  it 'lets set_data win over a flag of the same key' => sub {
    $span->set_flag(a => 1)->set_data('flag.evaluation.a' => 'mine');

    is_deeply $span->TO_JSON->{data}, { 'flag.evaluation.a' => 'mine' };
  };

  it 'puts the flags of a transaction into its trace context' => sub {
    my $transaction = Sentry::Tracing::Transaction->new->set_flag(a => 1);

    is_deeply $transaction->get_trace_context->{data},
      { 'flag.evaluation.a' => true };
  };

  it 'sends no data without flags' => sub {
    ok !exists $span->TO_JSON->{data};
  };
};

describe 'Feature flags of scopes' => sub {
  my $sentry;

  before each => sub {
    Sentry::Scope->_reset;
    $sentry = Sentry::Test->start;
    Sentry::SDK->init({ traces_sample_rate => 1 });
  };

  after each => sub {
    Sentry::Test->stop;
  };

  it 'add_feature_flag records on the isolation scope' => sub {
    Sentry::SDK->add_feature_flag(a => 1);

    is_deeply [
      Sentry::Scope->get_isolation_scope->feature_flags->entries,
      Sentry::Scope->get_current_scope->feature_flags->entries,
      ],
      [flags(a => !!1), []];
  };

  it 'events carry the flags of all scopes, merged' => sub {
    Sentry::SDK->get_global_scope->add_feature_flag(global => 1);
    Sentry::SDK->add_feature_flag(isolation => 1);
    Sentry::SDK->add_feature_flag(global    => 0);
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->add_feature_flag(current => 1);
      Sentry::SDK->capture_message('flagged');
    });

    is_deeply flag_context($sentry->last_event),
      {
        values => [
          { flag => 'isolation', result => true },
          { flag => 'global',    result => false },
          { flag => 'current',   result => true },
        ]
      };
  };

  it 'replaces flag values of the event, keeping its other keys' => sub {
    Sentry::SDK->add_feature_flag(a => 1);
    Sentry::SDK->capture_event({
      message  => 'given',
      contexts => { flags => { values => [], other => 1 } },
    });

    is_deeply flag_context($sentry->last_event),
      { values => [{ flag => 'a', result => true }], other => 1 };
  };

  it 'events without flags get no flags context' => sub {
    Sentry::SDK->capture_message('plain');

    ok !exists $sentry->last_event->{contexts}{flags};
  };

  it 'copies the flags into cloned scopes, without leaking back' => sub {
    Sentry::SDK->add_feature_flag(before => 1);
    Sentry::SDK->with_isolation_scope(sub ($scope) {
      Sentry::SDK->add_feature_flag(inside => 1);
      Sentry::SDK->with_scope(sub ($current) {
        $current->add_feature_flag(block => 1);
      });
      Sentry::SDK->capture_message('inside');
    });
    Sentry::SDK->capture_message('outside');

    is_deeply [map { flag_context($_) } $sentry->events->@*],
      [
        {
          values => [
            { flag => 'before', result => true },
            { flag => 'inside', result => true },
          ]
        },
        { values => [{ flag => 'before', result => true }] },
      ];
  };

  it 'clear removes the flags' => sub {
    my $scope = Sentry::Scope->get_isolation_scope;
    $scope->add_feature_flag(a => 1)->clear;

    ok $scope->feature_flags->is_empty;
  };

  it
    'the active span gets the flags evaluated in it, the transaction no context'
    => sub {
      my $transaction = Sentry::SDK->start_transaction({ name => 'flagged' });
      Sentry::SDK->with_scope(sub ($scope) {
        $scope->set_span($transaction);
        my $span = $transaction->start_child({ op => 'work' });
        $scope->set_span($span);
        Sentry::SDK->add_feature_flag(a => 1);
        $span->finish;
      });
      $transaction->finish;

      my ($sent) = $sentry->transactions->@*;
      is_deeply [
        $sent->{contexts}{trace}{data}, $sent->{spans}[0]{data},
        flag_context($sent),
      ],
      [undef, { 'flag.evaluation.a' => true }, undef];
    };
};

runtests;
