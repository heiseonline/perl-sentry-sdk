use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::FeatureFlags;
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::JSON   qw(false true);
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;
use Sentry::Tracing::Span;
use Sentry::Internal::Process ();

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

# https://develop.sentry.dev/sdk/foundations/client/integrations/feature-flags/#the-add_feature_flag-api
  it 'takes booleans, and 0 and 1, as results' => sub {
    $flags->set(zero => 0)
      ->set(one          => 1)
      ->set(string_zero  => '0')
      ->set(string_one   => '1')
      ->set(native_false => !!0)
      ->set(native_true  => !!1)
      ->set(json_false   => false)
      ->set(json_true    => true)
      ->set(ref_false    => \0)
      ->set(ref_true     => \1);

    is_deeply $flags->entries,
      flags(
        zero         => !!0,
        one          => !!1,
        string_zero  => !!0,
        string_one   => !!1,
        native_false => !!0,
        native_true  => !!1,
        json_false   => !!0,
        json_true    => !!1,
        ref_false    => !!0,
        ref_true     => !!1,
      );
  };

  it 'rejects other results and flags that are no names, with a warning' =>
    sub {
      my @rejected = (
        [a => 'off'],
        [a => 'true'],
        [a => ''],
        [a => undef],
        [a => 2],
        [a => [1]],
        [a => \'yes'],
        [undef, 1],
        ['',    1],
        [[],    1],
      );
      my @warnings = map {
        my ($flag, $result) = $_->@*;
        Sentry::Internal::Process->reset_for_tests;
        stderr_of { $flags->set($flag, $result) };
      } @rejected;

      my $ignored = '[Sentry] WARNING: Ignoring the feature flag';
      is_deeply [$flags->entries, \@warnings],
      [
        [],
        [
          (
            map {"$ignored 'a': its result $_ is no boolean\n"} q{'off'},
            q{'true'},
            q{''},
            'undef',
            q{'2'},
            'an ARRAY reference',
            'a SCALAR reference'
          ),
          ("[Sentry] WARNING: Ignoring a feature flag without name\n") x 3,
        ]
      ];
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

  it 'sets the flags as attributes with JSON booleans' => sub {
    $span->set_flag(a => 1)->set_flag(b => 0);
    $span->set_attribute(other => 'x');

    is_deeply $span->get_attributes,
      {
        'flag.evaluation.a'          => true,
        'flag.evaluation.b'          => false,
        other                        => 'x',
        'sentry.segment.name.source' => 'custom',
      };
  };

  it 'records the first MAX_FLAGS flags, and new results of those' => sub {
    my $child = Sentry::Tracing::Span->new(_root => $span);
    $child->set_flag("flag$_" => 1) for 1 .. Sentry::Tracing::Span::MAX_FLAGS;
    $child->set_flag(late     => 1);
    $child->set_flag(flag1    => 0);

    is_deeply $child->get_attributes,
      {
        (
          map { ("flag.evaluation.flag$_" => true) }
          2 .. Sentry::Tracing::Span::MAX_FLAGS
        ),
        'flag.evaluation.flag1' => false,
      };
  };

  it 'rejects results that are no booleans' => sub {
    my $child = Sentry::Tracing::Span->new(_root => $span);
    Sentry::Internal::Process->reset_for_tests;
    my $warning
      = stderr_of { $child->set_flag(a => 'off')->set_flag(b => !!1) };

    is_deeply [$child->get_attributes, $warning],
      [
        { 'flag.evaluation.b' => true },
        "[Sentry] WARNING: Ignoring the feature flag 'a': its result 'off' is no boolean\n"
      ];
  };

  it 'lets an attribute set later win over a flag of the same key' => sub {
    my $child = Sentry::Tracing::Span->new(_root => $span);
    $child->set_flag(a => 1)->set_attribute('flag.evaluation.a' => 'mine');

    is_deeply $child->get_attributes, { 'flag.evaluation.a' => 'mine' };
  };
};

describe 'Feature flags of scopes' => sub {
  my $sentry;

  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 })->reset;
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

  it 'add_feature_flag warns once for a result that is no boolean' => sub {
    my $span  = Sentry::SDK->start_span({ name => 'flagged' });
    my $child = Sentry::SDK->start_span({ name => 'work' });
    Sentry::Internal::Process->reset_for_tests;
    my $warning = stderr_of { Sentry::SDK->add_feature_flag(a => 'off') };
    $child->end;
    $span->end;

    is_deeply [
      Sentry::Scope->get_isolation_scope->feature_flags->entries,
      [map { $_->{attributes}{'flag.evaluation.a'} } $sentry->spans->@*],
      $warning,
      ],
      [
        [],
        [undef, undef],
        "[Sentry] WARNING: Ignoring the feature flag 'a': its result 'off' is no boolean\n"
      ];
  };

# https://develop.sentry.dev/sdk/foundations/client/integrations/feature-flags/#the-clear_feature_flags-api
  it 'clear_feature_flags removes those of the scope alone' => sub {
    Sentry::SDK->get_global_scope->add_feature_flag(global => 1);
    Sentry::SDK->add_feature_flag(isolation => 1);
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->add_feature_flag(current => 1);
      Sentry::Scope->get_isolation_scope->clear_feature_flags;
      Sentry::SDK->capture_message('flagged');
    });

    is_deeply flag_context($sentry->last_event),
      {
        values => [
          { flag => 'global',  result => true },
          { flag => 'current', result => true },
        ]
      };
  };

  it 'clear removes the flags' => sub {
    my $scope = Sentry::Scope->get_isolation_scope;
    $scope->add_feature_flag(a => 1)->clear;

    ok $scope->feature_flags->is_empty;
  };

  it 'the active span gets the flags evaluated in it, the root span none' =>
    sub {
      my $root = Sentry::SDK->start_span({ name => 'flagged' });
      my $span = Sentry::SDK->start_span({ name => 'work' });
      Sentry::SDK->add_feature_flag(a => 1);
      $span->end;
      $root->end;

      is_deeply [map { $_->{attributes}{'flag.evaluation.a'} }
        $sentry->spans->@*], [{ type => 'boolean', value => true }, undef];
    };
};

runtests;
