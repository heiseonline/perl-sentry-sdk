package Local::Client;
use Sentry::Internal::Base;

use Exporter 'import';
use Sentry::Client ();
use Sentry::Options ();
use Sentry::Scope ();
our @EXPORT_OK = qw(init_db_client);

# A client for the tests of a database integration. Query source is off
# unless asked for: whether a span crosses its threshold depends on the
# speed of the machine, not on the code under test.
sub init_db_client(%options) {
  Sentry::Scope->get_global_scope->set_client(
    Sentry::Client->new(
      options => Sentry::Options->new({
        enable_db_query_source => 0,
        %options,
      }),
    ),
  );
  return;
}

1;
