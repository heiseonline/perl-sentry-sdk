use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::SDK;
use Sentry::Test;
use Sentry::Test::Ids;
use Sentry::Util;

sub error_of ($code) {
  return eval { $code->(); 1 } ? undef : $@ =~ s/ at \S+ line \d+\.\n\z//r;
}

describe 'Sentry::Test::Ids' => sub {
  my $sentry;

  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  };

  after all => sub {
    Sentry::Test->stop;
  };

  it 'counts each kind of id from 1' => sub {
    my $ids         = Sentry::Test::Ids->sequential;
    my $transaction = Sentry::SDK->start_transaction({ name => 'job' });
    my $span        = $transaction->start_child({ op => 'db' });
    $span->finish;
    Sentry::SDK->capture_message('first');
    Sentry::SDK->monitor(nightly => sub { });
    Sentry::SDK->capture_message('second');
    $transaction->finish;
    my $sent = $sentry->last_transaction;

    is_deeply [
      [map { $_->{event_id} } $sentry->events->@*, $sent],
      $sentry->check_ins->[0]{check_in_id},
      $sent->{contexts}{trace}{trace_id},
      [$sent->{contexts}{trace}{span_id}, $sent->{spans}[0]{span_id}],
      ],
      [
        [map { Sentry::Test::Ids->event_id($_) } 1 .. 3],
        Sentry::Test::Ids->check_in_id(1), Sentry::Test::Ids->trace_id(1),
        # 2 went to the scope's own trace (see span_id in the POD)
        [map { Sentry::Test::Ids->span_id($_) } 1, 3],
      ];
  };

  it 'makes ids of the forms Sentry takes' => sub {
    is_deeply [
      Sentry::Test::Ids->event_id(1),   Sentry::Test::Ids->check_in_id(258),
      Sentry::Test::Ids->session_id(1), Sentry::Test::Ids->trace_id(1),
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
    my $ids    = Sentry::Test::Ids->sequential;
    my $active = $ids->is_active;
    $ids->restore;
    my $restored = [$ids->is_active, Sentry::Util::id_source()];
    { my $freed = Sentry::Test::Ids->sequential }
    Sentry::SDK->capture_message('random');

    is_deeply [
      $active, $restored, Sentry::Util::id_source(),
      $sentry->last_event->{event_id} ne Sentry::Test::Ids->event_id(1)
      ],
      [!!1, [!!0, undef], undef, !!1];
  };

  it 'refuses what would not work' => sub {
    my $ids = Sentry::Test::Ids->sequential;
    my @errors
      = (error_of(sub { my $other = Sentry::Test::Ids->sequential }));
    push @errors, error_of(sub { $ids->id_bytes(checkin => 16) });
    $ids->restore;
    push @errors, error_of(sub { Sentry::Test::Ids->sequential; 1 }), map {
      my $n = $_;
      error_of(sub { Sentry::Test::Ids->event_id($n) })
    } 0, 'one', undef;

    is_deeply \@errors,
      [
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
