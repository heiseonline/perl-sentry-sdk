package MyScript;
use Mojo::Base -base, -signatures;

use Mojo::Util 'dumper';
use MyIntegration;
use MyLib;
use Sentry::SDK;
use Sentry::Hub;
use Sentry::Severity;
use Try::Tiny;

Sentry::SDK->init({
  environment  => 'my environment',
  release      => '1.0.0',
  dist         => '12345',
  integrations => [MyIntegration->new],
  dsn          => $ENV{SENTRY_DSN},
});

sub main {
  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_tag(foo => 'bar');
  });
  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_tag(bar => 'baz');
  });
  Sentry::SDK->add_breadcrumb({
    message => 'my breadcrumb (warning)',
    level   => Sentry::Severity->Warning,
  });

  my $transaction = Sentry::SDK->start_transaction(
    {
      name    => 'MyScript',
      op      => 'http.server',
      request => { url => '/foo/bar', query => { bla => 'blubb' } }
    },
  );
  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_span($transaction);
  });
  try {
    my $s = MyLib->new(foo => 'my foo');
    $s->foo1('foo1 value');
  } catch {

    Sentry::SDK->capture_exception($_);
  };

  $transaction->set_http_status(200);
  $transaction->finish();
}

1;
