use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook qw(error_event);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

{

  package MyApp::Error;
  use Sentry::Internal::Base;
  use overload '""' => sub ($self, @) { $self->{message} }, fallback => 1;

  sub new       ($class, %fields) { return bless {%fields}, $class }
  sub service   ($self)           { return $self->{service} }
  sub statement ($self)           { return $self->{statement} }

  package MyApp::Error::Timeout;
  use Sentry::Internal::Base 'MyApp::Error';

  package MyApp::Error::Database;
  use Sentry::Internal::Base 'MyApp::Error';
}

describe 'Recipe: group errors your way' => sub {
  it 'gives timeouts of a service and database errors their fingerprints' =>
    sub {
      my $sentry = Sentry::Test->start;
      eval recipe('grouping') . "\n;1" or die $@;

      Sentry::SDK->capture_exception(MyApp::Error::Timeout->new(
        service => 'payments',
        message => 'payments timed out'
      ));
      Sentry::SDK->capture_exception(MyApp::Error::Database->new(
        statement => 'SELECT * FROM orders',
        message   => 'Deadlock'
      ));
      Sentry::SDK->capture_exception("Out of memory\n");

      is_matching $sentry->events,
      [
        error_event(
          {
            type   => 'MyApp::Error::Timeout',
            value  => 'payments timed out',
            module => 'MyApp::Error::Timeout'
          },
          fingerprint => ['timeout', 'payments']
        ),
        error_event(
          {
            type   => 'MyApp::Error::Database',
            value  => 'Deadlock',
            module => 'MyApp::Error::Database'
          },
          fingerprint => ['{{ default }}', 'SELECT * FROM orders']
        ),
        error_event({ type => 'Error', value => 'Out of memory' }),
      ];
    };
};

runtests;
