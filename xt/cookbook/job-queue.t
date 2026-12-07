use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook qw(error_event request_root_span);
use Local::Match    qw(is_matching of_type);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

{

  package My::Queue;
  use Sentry::Internal::Base;

  sub new  ($class)      { return bless [], $class }
  sub push ($self, $job) { push @$self, $job; return }
  sub next ($self)       { return shift @$self }
}

my @done;

sub run_job ($job) {
  push @done, $job->{type};
  die "No invoice address\n" if !$job->{order};
  return;
}

describe 'Recipe: follow a trace through a job queue' => sub {
  it 'continues the trace of the request in the worker, also for its error' =>
    sub {
      my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
      my $queue  = My::Queue->new;
      my %job    = (type => 'send-invoice');    # without order: it fails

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
          status         => 'error',
        )
      ];
      my $job_span = $sentry->root_spans->[1];
      is_matching $sentry->events,
      [
        error_event(
          { type => 'Error', value => 'No invoice address' },
          contexts => {
            os      => of_type('HASH'),
            runtime => of_type('HASH'),
            trace   => {
              op             => 'queue.process',
              parent_span_id => $request{span_id},
              span_id        => $job_span->{span_id},
              trace_id       => $request{trace_id},
            },
          },
          transaction => 'job send-invoice',
        )
      ];
    };
};

runtests;
