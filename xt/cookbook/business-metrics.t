use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook qw(metric);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

{

  package My::Order;
  use Sentry::Internal::Base;

  sub new     ($class, %fields) { return bless {%fields}, $class }
  sub payment ($self)           { return $self->{payment} }
  sub total   ($self)           { return $self->{total} }
}

describe 'Recipe: count business events' => sub {
  it 'sends the metrics, linked to the span of the request' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $order  = My::Order->new(payment => 'invoice', total => 99.5);
    my ($hits, $misses) = (3, 1);

    my $root = Sentry::SDK->start_span({ name => 'POST /orders' });
    eval recipe('business-metrics') . "\n;1" or die $@;
    $root->end;

    my %trace = $root->get_trace_context->%*;
    is_matching $sentry->metrics,
      [
        metric(
          counter => 'order.placed',
          1, { payment => { type => 'string', value => 'invoice' } }, %trace
        ),
        metric(distribution => 'order.total', 99.5, {}, %trace),
        metric(gauge => 'cache.hit_ratio', 0.75, {}, %trace, unit => 'ratio'),
      ];
  };
};

runtests;
