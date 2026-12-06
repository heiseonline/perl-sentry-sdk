use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook qw(request_root_span);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

{

  package My::Queue;
  use Sentry::Base;

  sub new  ($class)      { return bless [], $class }
  sub push ($self, $job) { push @$self, $job; return }
  sub next ($self)       { return shift @$self }
}

my @done;
sub run_job ($job) { push @done, $job->{type}; return }

describe 'Recipe: follow a trace through a job queue' => sub {
  it 'continues the trace of the request in the worker' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $queue  = My::Queue->new;
    my %job    = (type => 'send-invoice', order => 7);

    my $request = Sentry::SDK->start_span({ name => 'POST /orders' });
    eval recipe('job-queue/enqueue') . "\n;1" or die $@;
    $request->end;

    my $job = $queue->next;
    eval recipe('job-queue/worker') . "\n;1" or die $@;

    is_deeply \@done, ['send-invoice'];
    my %request = $request->get_trace_context->%*;
    is_matching $sentry->root_spans,
      [
        request_root_span('POST /orders', parent_span_id => undef),
        request_root_span(
          'job send-invoice',
          trace_id       => $request{trace_id},
          parent_span_id => $request{span_id},
        )
      ];
  };
};

runtests;
