package Fixture::RedisCommands;
use Sentry::Internal::Base;

# Fixture of t/integration-redis.t: the test asserts its lines literally;
# change both together. Not named Redis.pm: the test skips frames of files
# named so.

# A command failing, called by the application
sub increment ($redis, $key) {
  return $redis->incr($key);
}

1;
