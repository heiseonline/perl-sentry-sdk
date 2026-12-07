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

  sub new  ($class, @jobs) { return bless [@jobs], $class }
  sub next ($self)         { return shift @$self }
}

# The first job tags its errors before it fails
sub run_job ($job) {
  Sentry::SDK->set_tag(coupon => 'SPRING') if $job->{user_id} == 1;
  die "Job $job->{type} failed\n";
}

describe 'Recipe: keep the jobs of a long-running worker apart' => sub {
  it 'gives each job its own scopes and trace' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $queue  = My::Queue->new(
      { type => 'export', user_id => 1 },
      { type => 'import', user_id => 2 },
    );
    eval recipe('worker-isolation') . "\n;1" or die $@;

    my ($first, $second) = $sentry->root_spans->@*;
    is_matching [$first, $second],
      [
        request_root_span(
          'job export',
          parent_span_id => undef,
          status         => 'error'
        ),
        request_root_span(
          'job import',
          parent_span_id => undef,
          status         => 'error'
        ),
      ];
    isnt $first->{trace_id}, $second->{trace_id}, 'a trace per job';

    # Each error in the trace of its job, with the job's user only
    my %machine = (os => of_type('HASH'), runtime => of_type('HASH'));
    is_matching $sentry->events, [
      map {
        my ($span, $type, $user, @tags) = @$_;
        error_event(
          { type => 'Error', value => "Job $type failed" },
          contexts => {
            %machine,
            trace => {
              op       => 'queue.process',
              span_id  => $span->{span_id},
              trace_id => $span->{trace_id},
            }
          },
          transaction => "job $type",
          user        => { id => $user },
          @tags,
        )
      } [$first, 'export', 1, tags => { coupon => 'SPRING' }],
      [$second, 'import', 2]
    ];
  };
};

runtests;
