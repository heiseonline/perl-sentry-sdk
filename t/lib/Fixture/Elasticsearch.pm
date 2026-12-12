package Fixture::Elasticsearch;
use Sentry::Internal::Base;

# Fixture of t/integration-elasticsearch.t: the test asserts its lines
# literally; change both together.

# A request of the application, for query source
sub article ($es, $id) {
  return $es->get(index => 'articles', id => $id);
}

1;
