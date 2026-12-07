use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook        qw(error_event);
use Local::Match           qw(hex_id is_matching of_type uuid);
use Local::Recipe          qw(recipe);
use Sentry::Internal::JSON qw(true);
use Sentry::SDK;
use Sentry::Test;

{

  package My::Flags;
  use Sentry::Internal::Base;

  sub new        ($class, %flags) { return bless {%flags}, $class }
  sub is_enabled ($self, $name)   { return $self->{$name} }
}

describe 'Recipe: see which feature flags were on' => sub {
  it 'sends the flags with the errors of the request' => sub {
    my $sentry = Sentry::Test->start;
    my $flags  = My::Flags->new('new-checkout' => 1);

    Sentry::SDK->with_isolation_scope(sub ($) {
      eval recipe('feature-flags') . "\n;1" or die $@;
      Sentry::SDK->capture_exception("Payment failed\n");
    });

    is_matching $sentry->events,
      [
        error_event(
          { type => 'Error', value => 'Payment failed' },
          contexts => {
            flags => { values => [{ flag => 'new-checkout', result => true }] },
            os    => of_type('HASH'),
            runtime => of_type('HASH'),
            trace   => { span_id => hex_id(16), trace_id => uuid() },
          },
        )
      ];
  };
};

runtests;
