# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::Util 'dumper';
use Sentry::Cache;

describe 'Sentry::Cache' => sub {
  my $cache;

  before each => sub {
    $cache = Sentry::Cache->new;
  };

  it 'set()' => sub {
    $cache->set(foo => 'bar');

    is_deeply $cache->_cache => { foo => 'bar' };
  };

  it 'get()' => sub {
    $cache->set(foo => 'bar');
    is $cache->get('foo') => 'bar';
  };

  it 'evicts the oldest entries beyond max_entries' => sub {
    $cache->max_entries(2);
    $cache->set(a => 1);
    $cache->set(b => 2);
    $cache->set(a => 3);
    $cache->set(c => 4);

    is_deeply $cache->_cache => { b => 2, c => 4 };
  };

  it 'evicts the oldest entries beyond max_size, but keeps the newest' =>
    sub {
      $cache->max_size(10);
      $cache->set(a => 1, 4);
      $cache->set(b => 2, 4);
      $cache->set(c => 3, 4);
      my $after_c = { $cache->_cache->%* };
      $cache->set(d => 4, 20);

      is_deeply [$after_c, $cache->_cache, $cache->_size],
      [{ b => 2, c => 3 }, { d => 4 }, 20];
    };

  it 'keeps an entry set again, even if it was the oldest' => sub {
    $cache->max_size(10);
    $cache->set(a => 1, 5);
    $cache->set(b => 2, 4);
    $cache->set(a => 3, 8);

    is_deeply [$cache->_cache, $cache->_keys, $cache->_size],
      [{ a => 3 }, ['a'], 8];
  };

  it 'get_instance()' => sub {
    Sentry::Cache->get_instance()->set(foo => 'bar');

    is(Sentry::Cache->get_instance()->get('foo') => 'bar');
    is $cache->get('foo') => undef;
  };
};

runtests;
