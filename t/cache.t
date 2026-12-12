use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Cache;

# What $cache holds of @keys
sub contents ($cache, @keys) {
  return { map { ($_ => $cache->get($_)) } grep { $cache->exists($_) } @keys };
}

describe 'Sentry::Internal::Cache' => sub {
  my $cache;

  before each => sub {
    $cache = Sentry::Internal::Cache->new;
  };

  it 'set()' => sub {
    $cache->set(foo => 'bar');

    is_deeply contents($cache, 'foo'), { foo => 'bar' };
  };

  it 'get()' => sub {
    $cache->set(foo => 'bar');
    is $cache->get('foo') => 'bar';
  };

  it 'evicts the oldest entries beyond max_entries' => sub {
    $cache = Sentry::Internal::Cache->new(max_entries => 2);
    $cache->set(a => 1);
    $cache->set(b => 2);
    $cache->set(a => 3);
    $cache->set(c => 4);

    is_deeply contents($cache, qw(a b c)), { b => 2, c => 4 };
  };

  it 'evicts the oldest entries beyond max_size, but keeps the newest' =>
    sub {
      $cache = Sentry::Internal::Cache->new(max_size => 10);
      $cache->set(a => 1, 4);
      $cache->set(b => 2, 4);
      $cache->set(c => 3, 4);
      my $after_c = contents($cache, qw(a b c d));
      $cache->set(d => 4, 20);

      is_deeply [$after_c, contents($cache, qw(a b c d))],
      [{ b => 2, c => 3 }, { d => 4 }];
    };

  it 'keeps an entry set again, even if it was the oldest' => sub {
    $cache = Sentry::Internal::Cache->new(max_size => 10);
    $cache->set(a => 1, 5);
    $cache->set(b => 2, 4);
    $cache->set(a => 3, 8);
    my $after_a = contents($cache, qw(a b));

    # The size of a counts as set last: 8 and 2 fit
    $cache->set(c => 5, 2);

    is_deeply [$after_a, contents($cache, qw(a b c))],
      [{ a => 3 }, { a => 3, c => 5 }];
  };

  it 'get_instance()' => sub {
    Sentry::Internal::Cache->get_instance()->set(foo => 'bar');

    is(Sentry::Internal::Cache->get_instance()->get('foo') => 'bar');
    is $cache->get('foo') => undef;
  };
};

runtests;
