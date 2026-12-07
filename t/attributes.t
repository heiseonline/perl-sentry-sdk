use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Attributes qw(typed_attributes);
use Sentry::Internal::JSON       qw(false true);

describe 'Sentry::Internal::Attributes' => sub {
  describe 'typed_attributes()' => sub {
    it 'types plain values by how they were made' => sub {
      is_deeply typed_attributes({
        text  => 'a',
        int   => 42,
        float => 0.5,
        flag  => \0,
        list  => [1, 2],
        mixed => [1, 'a'],
        hash  => { a => 1 },
        }),
        {
          text  => { value => 'a',       type => 'string' },
          int   => { value => 42,        type => 'integer' },
          float => { value => 0.5,       type => 'double' },
          flag  => { value => false,     type => 'boolean' },
          list  => { value => [1, 2],    type => 'array' },
          mixed => { value => '[1,"a"]', type => 'string' },
          hash  => { value => '{"a":1}', type => 'string' },
        };
    };

    # Spec: foundations/state-management/scopes/attributes/#setting-attributes
    it 'takes a hash of value and unit for a value with its unit' => sub {
      is_deeply typed_attributes({
        duration => { value => 3600,   unit => 'second' },
        sizes    => { value => [1, 2], unit => 'byte' },
        plain    => { value => \1 },
        other    => { value => 1, unit => 'second', type => 'integer' },
        }),
        {
          duration => { value => 3600,   type => 'integer', unit => 'second' },
          sizes    => { value => [1, 2], type => 'array',   unit => 'byte' },
          plain    => { value => true,   type => 'boolean' },
          other    => {
            value => '{"type":"integer","unit":"second","value":1}',
            type  => 'string'
          },
        };
    };

    # https://develop.sentry.dev/sdk/telemetry/spans/#attribute-conventions
    it 'leaves out empty values' => sub {
      is_deeply typed_attributes({
        undefined       => undef,
        empty           => '',
        none            => [],
        no_value        => { value => '', unit => 'byte' },
        undefined_value => { value => undef },
        zero            => 0,
        space           => ' ',
        }),
        {
          zero  => { value => 0,   type => 'integer' },
          space => { value => ' ', type => 'string' },
        };
    };
  };
};

runtests;
