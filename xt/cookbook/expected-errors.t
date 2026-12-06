use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook qw(error_event);
use Local::Match    qw(anything is_matching timestamp uuid);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

{

  package MyApp::Error::Expected;
  use Sentry::Base;

  sub new     ($class, %fields) { return bless {%fields}, $class }
  sub message ($self)           { return $self->{message} }

  package MyApp::Error::NotFound;
  use Sentry::Base 'MyApp::Error::Expected';
}

describe 'Recipe: keep expected errors out of the issues' => sub {
  it 'drops them, logs them, and still reports the others' => sub {
    my $sentry = Sentry::Test->start;
    my $error  = MyApp::Error::NotFound->new(message => 'no order 42');

    eval recipe('expected-errors') . "\n;1" or die $@;
    Sentry::SDK->capture_exception($error);
    Sentry::SDK->capture_exception("Client closed connection\n");

    is_deeply $sentry->events, [];
    is_deeply $sentry->discarded_events,
      [{ reason => 'event_processor', category => 'error', quantity => 2 }];
    is_matching $sentry->logs,
      [{
        body            => 'Rejected: no order 42',
        level           => 'info',
        severity_number => 9,
        timestamp       => timestamp(),
        trace_id        => uuid(),
        attributes      => {
          'sentry.environment' => { type => 'string', value => 'production' },
          'sentry.message.template' =>
          { type => 'string', value => 'Rejected: %s' },
          'sentry.message.parameter.0' =>
          { type => 'string', value => 'no order 42' },
          'sentry.sdk.name'    => { type => 'string', value => 'sentry.perl' },
          'sentry.sdk.version' => { type => 'string', value => anything() },
          'server.address'     => { type => 'string', value => anything() },
        },
      }];

    Sentry::SDK->capture_exception("Out of memory\n");
    is_matching $sentry->events,
      [error_event({ type => 'Error', value => 'Out of memory' })];
  };
};

runtests;
