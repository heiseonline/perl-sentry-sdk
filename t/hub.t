use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Sentry::Hub;
use Test::Exception;
use Test::Spec;

describe 'Sentry::Hub' => sub {
  my $hub;

  before each => sub {
    $hub = Sentry::Hub->get_current_hub();
    $hub->reset();
    $hub->client(undef);
  };

  describe 'with_scope()' => sub {
    it 'propagates exceptions and pops the scope' => sub {
      throws_ok {
        $hub->with_scope(sub ($scope) {
          die "boom\n";
        })
      }
      qr/^boom$/;

      is scalar $hub->scopes->@*, 1;
    };

    it 'returns the result of the callback' => sub {
      is $hub->with_scope(sub ($scope) {42}), 42;
    };
  };

  describe 'start_transaction()' => sub {
    it 'returns an unsampled transaction without a client' => sub {
      my $transaction = $hub->start_transaction({ name => 'foo' });

      isa_ok $transaction, 'Sentry::Tracing::Transaction';
      is $transaction->sampled, 0;
    };
  };
};

runtests;
