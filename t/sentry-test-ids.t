use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::SDK;
use Sentry::Test;
use Sentry::Test::Ids;
use Sentry::Internal::Id;

sub error_of($code) {
  return eval {
    $code->();
    1;
  }
    ? undef
    : $@ =~ s/ at \S+ line \d+\.\n\z//r;
}

describe 'Sentry::Test::Ids' => sub {
  my $sentry;

  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  };

  after all => sub { Sentry::Test->stop };

  it 'counts each kind of id from 1' => sub {
    my $ids = Sentry::Test::Ids->sequential;
    my $root = Sentry::SDK->start_span({ name => 'job' });
    Sentry::SDK->start_span({ name => 'query' })->end;
    Sentry::SDK->capture_message('first');
    Sentry::SDK->monitor(nightly => sub {});
    Sentry::SDK->capture_message('second');
    $root->end;

    is_deeply
      [
        [map { $_->{event_id} } $sentry->events->@*],
        $sentry->check_ins->[0]{check_in_id},
        [map { [$_->@{qw(name trace_id span_id)}] } $sentry->spans->@*],
      ],
      [
        [map { Sentry::Test::Ids->event_id($_) } 1 .. 2],
        Sentry::Test::Ids->check_in_id(1),
        [
          [
            'query',
            Sentry::Test::Ids->trace_id(1),
            Sentry::Test::Ids->span_id(2),
          ],
          [
            'job',
            Sentry::Test::Ids->trace_id(1),
            Sentry::Test::Ids->span_id(1),
          ],
        ],
      ];
  };

  it 'makes ids of the forms Sentry takes' => sub {
    is_deeply
      [
        Sentry::Test::Ids->event_id(1),
        Sentry::Test::Ids->check_in_id(258),
        Sentry::Test::Ids->session_id(1),
        Sentry::Test::Ids->trace_id(1),
        Sentry::Test::Ids->span_id(255),
      ],
      [
        '00000000000040008000000000000001',
        '00000000000040008000000000000102',
        '00000000-0000-4000-8000-000000000001',
        '00000000000000000000000000000001',
        '00000000000000ff',
      ];
  };

  it 'leaves ids random once restored or freed' => sub {
    my $ids = Sentry::Test::Ids->sequential;
    my $active = $ids->is_active;
    $ids->restore;
    my $restored = [$ids->is_active, Sentry::Internal::Id::source()];
    {
      my $freed = Sentry::Test::Ids->sequential;
    }
    Sentry::SDK->capture_message('random');

    is_deeply
      [
        $active,
        $restored,
        Sentry::Internal::Id::source(),
        $sentry->last_event->{event_id} ne Sentry::Test::Ids->event_id(1),
      ],
      [!!1, [!!0, undef], undef, !!1];
  };

  it 'refuses what would not work' => sub {
    my $ids = Sentry::Test::Ids->sequential;
    my @errors = (error_of(sub { my $other = Sentry::Test::Ids->sequential }));
    push @errors, error_of(sub { $ids->id_bytes(checkin => 16) });
    $ids->restore;
    push @errors,
      error_of(sub {
        Sentry::Test::Ids->sequential;
        1;
      }),
      map {
        my $n = $_;
        error_of(sub { Sentry::Test::Ids->event_id($n) });
      } 0, 'one', undef;

    is_deeply \@errors, [
      'Ids are sequential already',
      'Unknown kind of id: checkin',
      'Keep the object sequential returns: freed, ids are random again',
      q{Ids count from 1, not '0'},
      q{Ids count from 1, not 'one'},
      q{Ids count from 1, not 'undef'},
    ];
  };
};

runtests;
