use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::GraphQL::Document;

describe 'Sentry::Internal::GraphQL::Document' => sub {
  describe 'operation' => sub {
    my $operation = sub (@args) {
      return Sentry::Internal::GraphQL::Document->operation(@args);
    };

    it 'is the only operation of the document' => sub {
      is_deeply
        [
          map { $operation->($_) }
            'query GetUser($id: ID!) { user(id: $id) }',
            'mutation{a}',
            "subscription OnEvent\n{ event }",
            '{ a }',
            'query { a }',
            'query query { a }',
        ],
        [
          { type => 'query', name => 'GetUser' },
          { type => 'mutation' },
          { type => 'subscription', name => 'OnEvent' },
          { type => 'query' },
          { type => 'query' },
          { type => 'query', name => 'query' },
        ];
    };

    it 'skips fragments, comments, strings, variables and directives' => sub {
      is_deeply $operation->(<<'GRAPHQL'), { type => 'query', name => 'Q' };
# query Commented { a }
fragment Fields on User { name }
query Q($filter: Filter = {name: "query X {"}) @cached(ttl: 1) {
  users(note: """mutation M { b }""") { ...Fields }
}
GRAPHQL
    };

    it 'is the one named by the operation name' => sub {
      my $document = 'query A { a } mutation B { b }';
      is_deeply
        [
          $operation->($document, 'B'),
          $operation->($document, 'C'),
          $operation->($document),
        ],
        [{ type => 'mutation', name => 'B' }, { name => 'C' }, {}];
    };

    it 'is unknown in documents it cannot read' => sub {
      is_deeply
        [
          map { $operation->($_) }
            undef,
            '',
            'query',
            'query "unterminated {',
            'type User { name: String }',
        ],
        [{}, {}, {}, {}, {}];
    };
  };
};

runtests;
